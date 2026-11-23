defmodule ExAgent.Memory.Files do
  @moduledoc false
  # Pure memory commands over one scope's files: `%{"/memories/a.md" => text}`.
  # Directories are implicit (a path prefix of some file). Every command returns
  # `{:read, text}`, `{:write, files, text}` or `{:error, text}`; texts are written
  # for the model.

  @root "/memories"
  @max_path_bytes 255
  @max_segment_bytes 100
  @max_depth 8
  @max_match_lines 10

  defguardp is_json_integer(n) when is_integer(n) or (is_float(n) and n == trunc(n))

  @type files :: %{String.t() => String.t()}
  @type limits :: %{
          max_file_bytes: pos_integer(),
          max_total_bytes: pos_integer(),
          max_files: pos_integer()
        }

  @spec root() :: String.t()
  def root, do: @root

  @doc false
  @spec run(
          files(),
          map(),
          limits(),
          boolean() | %{read_only: boolean(), overwrite_on_create: boolean()}
        ) ::
          {:read, String.t()} | {:write, files(), String.t()} | {:error, String.t()}
  # Tools created before the policy included overwrite_on_create pass a boolean.
  def run(files, args, limits, read_only) when is_boolean(read_only),
    do: run(files, args, limits, %{read_only: read_only, overwrite_on_create: true})

  def run(files, %{"command" => "view"} = args, _limits, _policy), do: view(files, args)

  def run(_files, %{"command" => command}, _limits, %{read_only: true}) when is_binary(command),
    do: {:error, "Memory is read-only here; only the view command is available."}

  def run(files, %{"command" => "create"} = args, limits, policy),
    do: create(files, args, limits, policy.overwrite_on_create)

  def run(files, %{"command" => "str_replace"} = args, limits, _),
    do: str_replace(files, args, limits)

  def run(files, %{"command" => "insert"} = args, limits, _),
    do: insert(files, args, limits)

  def run(files, %{"command" => "delete"} = args, _limits, _), do: delete(files, args)

  def run(files, %{"command" => "rename"} = args, _limits, _), do: rename(files, args)

  def run(_files, %{"command" => command}, _limits, _) when is_binary(command),
    do:
      {:error,
       "Unknown command #{inspect(command)}. Use view, create, str_replace, insert, delete or rename."}

  def run(_files, _args, _limits, _), do: {:error, "`command` is required."}

  # ----- paths ----------------------------------------------------------------

  @doc false
  @spec path(term()) :: {:ok, String.t()} | {:error, String.t()}
  def path(path) when is_binary(path) do
    # One spelling per name: composed and decomposed accents are the same file.
    path = if String.valid?(path), do: :unicode.characters_to_nfc_binary(path), else: path
    trimmed = String.trim_trailing(path, "/")

    cond do
      not String.valid?(path) or byte_size(path) > @max_path_bytes ->
        {:error, "Invalid path: use at most #{@max_path_bytes} bytes of text."}

      trimmed == @root ->
        {:ok, @root}

      String.starts_with?(trimmed, @root <> "/") ->
        segments = trimmed |> String.replace_prefix(@root <> "/", "") |> String.split("/")

        if length(segments) <= @max_depth and Enum.all?(segments, &segment?/1),
          do: {:ok, @root <> "/" <> Enum.join(segments, "/")},
          else: {:error, "Invalid path #{inspect(path)}: #{path_rules()}"}

      true ->
        {:error, "Invalid path #{inspect(path)}: paths must start with /memories."}
    end
  end

  def path(nil), do: {:error, "`path` is required."}
  def path(_), do: {:error, "`path` must be a string."}

  defp path_rules,
    do:
      "use names separated by single slashes, at most #{@max_depth} levels, " <>
        "without '.', '..', hidden names, control characters or < > \" characters."

  defp segment?(segment) do
    segment != "" and byte_size(segment) <= @max_segment_bytes and
      not String.starts_with?(segment, ".") and
      not String.contains?(segment, ["\\", "<", ">", "\""]) and
      not Regex.match?(~r/[\p{C}\p{Zl}\p{Zp}]/u, segment)
  end

  @doc false
  @spec valid_files?(term()) :: boolean()
  def valid_files?(files) when is_map(files) and not is_struct(files) do
    Enum.all?(files, fn {path, text} ->
      is_binary(path) and is_binary(text) and String.valid?(text) and
        match?({:ok, ^path}, path(path)) and path != @root and is_nil(parent_file(files, path))
    end)
  end

  def valid_files?(_), do: false

  # ----- view -----------------------------------------------------------------

  defp view(files, args) do
    with {:ok, path} <- path(args["path"]) do
      cond do
        Map.has_key?(files, path) -> view_file(path, Map.fetch!(files, path), args["view_range"])
        dir?(files, path) -> {:read, listing(files, path)}
        true -> missing(path)
      end
    end
  end

  defp view_file(path, text, nil), do: view_file(path, text, [1, -1])

  defp view_file(path, text, [first, last])
       when is_json_integer(first) and is_json_integer(last) and first >= 1 and
              (last == -1 or last >= first) do
    first = trunc(first)

    case line_start(text, first - 1, 0, 0) do
      {:ok, offset} ->
        lines = text |> binary_part(offset, byte_size(text) - offset) |> String.splitter("\n")
        page = if last == -1, do: lines, else: Stream.take(lines, trunc(last) - first + 1)

        body =
          if text == "" do
            "(empty file)"
          else
            page
            |> Stream.with_index(first)
            |> Enum.map_join("\n", fn {line, n} ->
              String.pad_leading(Integer.to_string(n), 6) <> "\t" <> line
            end)
          end

        {:read, "Here's the content of #{path} with line numbers:\n" <> body}

      {:eof, count} ->
        invalid_view_range(count)
    end
  end

  defp view_file(_path, text, [first, last])
       when is_json_integer(first) and is_json_integer(last) do
    {:eof, count} = line_start(text, :eof, 0, 0)
    invalid_view_range(count)
  end

  defp view_file(_path, _text, _range), do: {:error, "view_range must be [start_line, end_line]."}

  defp invalid_view_range(count) do
    {:error,
     "Invalid view_range: the file has #{count} lines; use a start from 1 to #{count} " <>
       "and an end at or after the start, or -1 for the last line."}
  end

  defp listing(files, dir) do
    prefix = dir <> "/"

    entries =
      files
      |> Enum.filter(fn {path, _} -> String.starts_with?(path, prefix) end)
      |> Enum.map(fn {path, text} ->
        rest = binary_part(path, byte_size(prefix), byte_size(path) - byte_size(prefix))
        {String.split(rest, "/"), byte_size(text)}
      end)

    if entries == [] do
      "The directory #{dir} is empty."
    else
      lines =
        entries
        |> Enum.flat_map(fn
          {[name], size} -> [{[name], {:file, size}}]
          {[d, name], size} -> [{[d], :dir}, {[d, name], {:file, size}}]
          {[d, sub | _], _} -> [{[d], :dir}, {[d, sub], :dir}]
        end)
        |> Enum.reduce(%{}, fn
          {key, {:file, size}}, acc ->
            Map.put(acc, key, {:file, size})

          {key, :dir}, acc ->
            Map.update(acc, key, {:dir, 1}, fn {:dir, n} -> {:dir, n + 1} end)
        end)
        |> Enum.sort_by(fn {key, _} -> key end)
        |> Enum.map(fn
          {key, {:file, size}} -> "- #{prefix}#{Enum.join(key, "/")} (#{size} bytes)"
          {key, {:dir, _}} -> "- #{prefix}#{Enum.join(key, "/")}/"
        end)

      "Files and directories in #{dir} (up to 2 levels):\n" <> Enum.join(lines, "\n")
    end
  end

  # ----- writes -----------------------------------------------------------------

  defp put_file(files, path, contents, message, limits) do
    size = IO.iodata_length(contents)
    growth = size - byte_size(Map.get(files, path, ""))

    cond do
      growth > 0 and size > limits.max_file_bytes ->
        {:error,
         "A memory file may hold at most #{limits.max_file_bytes} bytes. " <>
           "Keep files concise or split the content."}

      map_size(files) >= limits.max_files and not Map.has_key?(files, path) ->
        {:error,
         "Memory may hold at most #{limits.max_files} files. Merge or delete obsolete files first."}

      true ->
        with :ok <- check_total_growth(files, growth, limits.max_total_bytes) do
          {:write, Map.put(files, path, IO.iodata_to_binary(contents)), message}
        end
    end
  end

  defp check_total_growth(_files, growth, _limit) when growth <= 0, do: :ok

  defp check_total_growth(files, growth, limit) do
    total = Enum.reduce(files, growth, fn {_, text}, sum -> sum + byte_size(text) end)

    if total > limit do
      {:error,
       "Memory is full: #{total} of #{limit} bytes. Condense or delete obsolete content first."}
    else
      :ok
    end
  end

  defp create(files, args, limits, overwrite_on_create) do
    with {:ok, path} <- path(args["path"]),
         {:ok, text} <- string(args, "file_text"),
         :ok <- creatable(files, path) do
      exists = Map.has_key?(files, path)

      if exists and not overwrite_on_create do
        {:error, "#{path} already exists. View it before editing, or choose another path."}
      else
        verb = if exists, do: "overwritten", else: "created"
        put_file(files, path, text, "File #{verb} successfully at: #{path}", limits)
      end
    end
  end

  defp creatable(_files, @root),
    do: {:error, "#{@root} is the memory directory; create a file inside it."}

  defp creatable(files, path) do
    cond do
      dir?(files, path) ->
        {:error, "#{path} is a directory."}

      parent_file(files, path) ->
        {:error, "#{parent_file(files, path)} is a file, not a directory."}

      true ->
        :ok
    end
  end

  defp str_replace(files, args, limits) do
    with {:ok, path} <- path(args["path"]),
         {:ok, text} <- file(files, path),
         {:ok, old} <- string(args, "old_str"),
         :ok <- if(old == "", do: {:error, "old_str must not be empty."}, else: :ok),
         {:ok, new} <- optional_string(args, "new_str") do
      pattern = :binary.compile_pattern(old)

      case sample_matches(text, pattern, 0, 0, []) do
        {0, []} ->
          {:error, "No replacement was performed: old_str did not appear verbatim in #{path}."}

        {1, [at]} ->
          size = byte_size(old)
          # The scan counts disjoint occurrences. An overlapping one
          # can start up to size - 1 bytes later; the window must fit its end too.
          start = at + 1
          window = min(byte_size(text) - start, 2 * (size - 1))

          case :binary.match(text, pattern, scope: {start, window}) do
            :nomatch ->
              before = binary_part(text, 0, at)
              rest = binary_part(text, at + size, byte_size(text) - at - size)

              updated = [before, new, rest]
              put_file(files, path, updated, "The memory file #{path} has been edited.", limits)

            {second, _} ->
              [first_line, second_line] = match_lines(text, [at, second])

              {:error,
               "No replacement was performed: old_str has overlapping matches in #{path} " <>
                 "starting on lines #{first_line} and #{second_line}. " <>
                 "Include more context so it is unique."}
          end

        {count, positions} ->
          lines = text |> match_lines(positions) |> Enum.join(", ")

          remaining =
            if count > @max_match_lines, do: ", and #{count - @max_match_lines} more", else: ""

          {:error,
           "No replacement was performed: old_str appears #{count} times in " <>
             "#{path} (lines #{lines}#{remaining}). Include more context so it is unique."}
      end
    end
  end

  defp sample_matches(text, pattern, start, count, positions) do
    case :binary.match(text, pattern, scope: {start, byte_size(text) - start}) do
      :nomatch ->
        {count, Enum.reverse(positions)}

      {at, size} ->
        positions = if count < @max_match_lines, do: [at | positions], else: positions
        sample_matches(text, pattern, at + size, count + 1, positions)
    end
  end

  defp match_lines(text, positions) do
    {lines, _} =
      Enum.map_reduce(positions, {0, 1}, fn at, {previous, line} ->
        line = count_lines(binary_part(text, previous, at - previous), line)
        {line, {at, line}}
      end)

    lines
  end

  defp count_lines(<<>>, line), do: line
  defp count_lines(<<?\n, rest::binary>>, line), do: count_lines(rest, line + 1)
  defp count_lines(<<_, rest::binary>>, line), do: count_lines(rest, line)

  defp insert(files, args, limits) do
    with {:ok, path} <- path(args["path"]),
         {:ok, text} <- file(files, path),
         {:ok, line} <- integer(args, "insert_line"),
         {:ok, insert} <- string(args, "insert_text"),
         {:ok, position} <- insertion_position(text, line) do
      # Each CRLF counts as one line break in view. Use it for new breaks
      # only when the file already uses CRLF throughout.
      crlf? = String.contains?(text, "\r\n") and not Regex.match?(~r/(?<!\r)\n/, text)
      separator = if crlf?, do: "\r\n", else: "\n"
      inserted = insertion_text(insert, separator)

      updated =
        case position do
          :append ->
            [text, separator, inserted]

          offset ->
            before = binary_part(text, 0, offset)
            rest = binary_part(text, offset, byte_size(text) - offset)
            [before, inserted, separator, rest]
        end

      put_file(files, path, updated, "The memory file #{path} has been edited.", limits)
    end
  end

  defp insertion_position(text, line) do
    case line_start(text, line, 0, 0) do
      {:ok, _} = position ->
        position

      {:eof, ^line} ->
        {:ok, :append}

      {:eof, count} ->
        {:error,
         "Invalid insert_line #{line}: use 0 (top of the file) to #{count} " <>
           "(after the last line)."}
    end
  end

  # Find a zero-based line start, or count through the last line for :eof.
  defp line_start(_text, index, index, offset), do: {:ok, offset}

  defp line_start(text, target, index, offset) do
    case :binary.match(text, "\n", scope: {offset, byte_size(text) - offset}) do
      {at, 1} -> line_start(text, target, index + 1, at + 1)
      :nomatch -> {:eof, index + 1}
    end
  end

  # One trailing newline in insert_text terminates the last inserted line.
  defp insertion_text(insert, "\n"), do: String.replace_suffix(insert, "\n", "")

  defp insertion_text(insert, "\r\n") do
    insert
    |> String.splitter(["\r\n", "\n"])
    |> Enum.reduce(nil, fn
      line, nil -> line
      line, acc -> <<acc::binary, "\r\n", line::binary>>
    end)
    |> String.replace_suffix("\r\n", "")
  end

  defp delete(files, args) do
    with {:ok, path} <- path(args["path"]) do
      cond do
        path == @root ->
          {:error, "The memory directory itself cannot be deleted; delete files inside it."}

        Map.has_key?(files, path) ->
          {:write, Map.delete(files, path), "Successfully deleted #{path}"}

        dir?(files, path) ->
          {gone, kept} =
            Map.split_with(files, fn {p, _} -> String.starts_with?(p, path <> "/") end)

          {:write, kept, "Successfully deleted #{path} (#{map_size(gone)} files)"}

        true ->
          missing(path)
      end
    end
  end

  defp rename(files, args) do
    with {:ok, from} <- named_path(args, "old_path"),
         {:ok, to} <- named_path(args, "new_path") do
      cond do
        from == @root or to == @root ->
          {:error, "The memory directory itself cannot be renamed."}

        not Map.has_key?(files, from) and not dir?(files, from) ->
          missing(from)

        Map.has_key?(files, to) or dir?(files, to) ->
          {:error, "#{to} already exists; delete it first or choose another name."}

        String.starts_with?(to, from <> "/") ->
          {:error, "Cannot move #{from} inside itself."}

        parent_file(files, to) ->
          {:error, "#{parent_file(files, to)} is a file, not a directory."}

        true ->
          renamed =
            Map.new(files, fn {path, text} ->
              cond do
                path == from ->
                  {to, text}

                String.starts_with?(path, from <> "/") ->
                  {to <> String.replace_prefix(path, from, ""), text}

                true ->
                  {path, text}
              end
            end)

          if valid_files?(renamed),
            do: {:write, renamed, "Successfully renamed #{from} to #{to}"},
            else: {:error, "The new path would be too long or too deep."}
      end
    end
  end

  # ----- helpers ----------------------------------------------------------------

  defp named_path(args, key) do
    if Map.has_key?(args, key) and args[key] != nil,
      do: path(args[key]),
      else: {:error, "`#{key}` is required."}
  end

  defp dir?(_files, @root), do: true
  defp dir?(files, path), do: Enum.any?(Map.keys(files), &String.starts_with?(&1, path <> "/"))

  defp parent_file(files, path) do
    path
    |> String.split("/")
    |> Enum.drop(-1)
    |> Enum.scan(&(&2 <> "/" <> &1))
    |> Enum.find(&Map.has_key?(files, &1))
  end

  defp file(files, path) do
    case Map.fetch(files, path) do
      {:ok, text} -> {:ok, text}
      :error -> if dir?(files, path), do: {:error, "#{path} is a directory."}, else: missing(path)
    end
  end

  defp missing(path), do: {:error, "The path #{path} does not exist."}

  defp string(args, key) do
    case args[key] do
      text when is_binary(text) -> {:ok, text}
      nil -> {:error, "`#{key}` is required."}
      _ -> {:error, "`#{key}` must be a string."}
    end
  end

  defp optional_string(args, key) do
    case args[key] do
      nil -> {:ok, ""}
      text when is_binary(text) -> {:ok, text}
      _ -> {:error, "`#{key}` must be a string."}
    end
  end

  defp integer(args, key) do
    case args[key] do
      n when is_json_integer(n) -> {:ok, trunc(n)}
      nil -> {:error, "`#{key}` is required."}
      _ -> {:error, "`#{key}` must be an integer."}
    end
  end
end
