defmodule ExAgent.Workspace do
  @moduledoc stability: :candidate
  @moduledoc """
  Mount bounded text storage as ordinary, permission-controlled agent tools.
  By default only `/scratch` is mounted, with run-local ETS storage. Supply
  `:mounts` to choose the exposed top-level paths. Each entry is
  `{"/name", backend, :read_only | :read_write}`. A custom backend is
  `{module, handle}` implementing `ExAgent.Workspace.Backend`.

  **Stability — Candidate.**

  `ls` lists direct children. `glob` matches basenames recursively using a
  literal or a single `*` wildcard. `grep` finds files containing a literal.
  Both searches stay inside the selected mount. `read_file` pages by UTF-8
  byte offset. `write_file` replaces the whole file and `edit_file` requires
  exactly one occurrence, counting overlaps. All mutations are exclusive tools.
  """
  use ExAgent.Capability
  alias ExAgent.{Options, Tool}
  alias ExAgent.Workspace.{Backend, Directory, Memory, Results, Scratch}
  defstruct [:mounts, :limits, :max_results]
  @writes ~w(write_file edit_file)
  @modes [:read_only, :read_write]
  @descriptions [
    {"ls", "List direct children at an absolute virtual path. Use / for mount names.", []},
    {"read_file", "Read a file page at a UTF-8 byte offset. Continue with next_offset.",
     [:offset, :limit]},
    {"write_file", "Create or overwrite a text file at path.", [:text]},
    {"edit_file", "Replace one exact, unique occurrence of old with new.", [:old, :new]},
    {"glob", "Find files recursively below path whose basename matches pattern (zero or one *).",
     [:pattern]},
    {"grep", "Find files recursively below path containing the literal pattern.", [:pattern]}
  ]

  @doc "Use an existing Memory backend with a host-selected scope or context function."
  @spec memory(ExAgent.Memory.t(), String.t() | (ExAgent.RunContext.t() -> String.t())) ::
          {module(), term()}
  def memory(backend, scope) do
    Options.check!(
      is_function(scope, 1) or (is_binary(scope) and byte_size(scope) in 1..200),
      "Workspace.memory",
      :scope,
      "a nonempty scope of at most 200 bytes or a unary function"
    )

    {Memory, {ExAgent.Memory.normalize!(backend), scope}}
  end

  @doc "Mount an existing, host-controlled POSIX directory."
  @spec directory(String.t()) :: {module(), term()}
  def directory(root), do: {Directory, Directory.config!(root)}

  @doc "Expose known offloaded result references by filename in a read-only mount."
  @spec results(ExAgent.Tool.ResultStore.t()) :: {module(), term()}
  def results(store) do
    Options.check!(
      ExAgent.Tool.ResultStore.valid?(store),
      "Workspace.results",
      :store,
      "a ResultStore backend"
    )

    {Results, store}
  end

  @doc """
  Build the six workspace tools. Defaults are 32 KiB per file, 128 KiB per
  mount, 128 entries per scan (including directories), and 32 results. The
  maximum settings are 1 MiB, 8 MiB, 1024 entries and 128 results respectively.
  The total byte limit also bounds the bytes examined by a grep.
  """
  @spec capability(keyword()) :: ExAgent.Capability.t()
  def capability(opts \\ []) do
    opts =
      Options.validate!(opts, "Workspace",
        mounts: [{"/scratch", :scratch, :read_write}],
        max_file_bytes: 32_768,
        max_total_bytes: 131_072,
        max_entries: 128,
        max_results: 32
      )

    for {key, max} <- [
          max_file_bytes: 1_048_576,
          max_total_bytes: 8_388_608,
          max_entries: 1024,
          max_results: 128
        ] do
      Options.check!(is_integer(opts[key]) and opts[key] in 1..max, "Workspace", key, "1..#{max}")
    end

    mounts = opts[:mounts]

    Options.check!(
      is_list(mounts) and length(mounts) in 1..32,
      "Workspace",
      :mounts,
      "1..32 mounts"
    )

    table =
      Map.new(mounts, fn
        {"/" <> name, backend, mode} when mode in @modes ->
          Options.check!(
            valid_name?(name) and not String.contains?(name, "/"),
            "Workspace",
            :mounts,
            "top-level mount names"
          )

          {module, handle} =
            case backend do
              :scratch -> {Scratch, name}
              {mod, _} = pair when is_atom(mod) -> pair
              _ -> Options.invalid!("Workspace", :mounts, "a Workspace backend")
            end

          Options.check!(
            Code.ensure_loaded?(module) and
              Enum.all?(Backend.behaviour_info(:callbacks), fn {fun, arity} ->
                function_exported?(module, fun, arity)
              end),
            "Workspace",
            :mounts,
            "a Workspace backend"
          )

          Options.check!(
            module != Results or mode == :read_only,
            "Workspace",
            :mounts,
            "read-only result mounts"
          )

          {name, {module, handle, mode}}

        _ ->
          Options.invalid!("Workspace", :mounts, "{absolute mount name, backend, access} entries")
      end)

    Options.check!(map_size(table) == length(mounts), "Workspace", :mounts, "unique mount paths")

    %__MODULE__{
      mounts: table,
      limits: %{
        file_bytes: opts[:max_file_bytes],
        total_bytes: opts[:max_total_bytes],
        entries: opts[:max_entries]
      },
      max_results: opts[:max_results]
    }
  end

  @impl true
  def tools(cap) do
    mounts =
      cap.mounts
      |> Enum.sort()
      |> Enum.map_join(", ", fn {name, {module, _, access}} ->
        kind =
          case module do
            Scratch -> "run scratch"
            Directory -> "directory"
            Memory -> "memory"
            Results -> "result references"
            _ -> "custom"
          end

        "/#{name} (#{kind}, #{access})"
      end)

    Enum.map(@descriptions, fn {name, description, keys} ->
      props = Map.new([:path | keys], fn key -> {Atom.to_string(key), property(key, cap)} end)
      required = Map.keys(Map.drop(props, ["offset", "limit"]))

      Tool.new(
        name: name,
        description: description <> " Mounts: " <> mounts,
        concurrency: if(name in @writes, do: :exclusive, else: :parallel),
        parameters_json_schema: %{
          "type" => "object",
          "properties" => props,
          "required" => required,
          "additionalProperties" => false
        },
        call:
          Tool.JSON.with_string_keys(fn ctx, args ->
            case dispatch(cap, name, ctx, args) do
              {:error, reason} -> {:tool_error, "Workspace: " <> Atom.to_string(reason)}
              result -> result
            end
          end)
      )
    end)
  end

  defp property(:offset, _), do: %{"type" => "integer", "minimum" => 0}
  defp property(:limit, _), do: %{"type" => "integer", "minimum" => 4, "maximum" => 4096}
  defp property(:pattern, _), do: %{"type" => "string", "minLength" => 1, "maxLength" => 128}
  defp property(:path, _), do: %{"type" => "string", "minLength" => 1, "maxLength" => 255}
  defp property(_, cap), do: %{"type" => "string", "maxLength" => cap.limits.file_bytes}

  defp dispatch(cap, "ls", _, %{"path" => "/"}) do
    entries = cap.mounts |> Map.keys() |> Enum.sort() |> Enum.map(&("/" <> &1))
    page(entries, cap.max_results)
  end

  defp dispatch(cap, name, ctx, %{"path" => "/" <> relative} = args) do
    with true <- valid_name?(relative),
         [mount | rest] = String.split(relative, "/"),
         {:ok, {module, handle, mode}} <- Map.fetch(cap.mounts, mount) do
      file = Enum.join(rest, "/")

      cond do
        name in @writes and mode == :read_only -> {:error, :read_only}
        name in ["read_file" | @writes] and file == "" -> {:error, :not_file}
        true -> operate(name, {module, handle, ctx, cap.limits}, file, args, mount, cap)
      end
    else
      _ -> {:error, :invalid_path}
    end
  end

  defp dispatch(_, _, _, _), do: {:error, :invalid_path}

  @doc false
  def valid_name?(path) do
    full = "/memories/" <> path

    path != "" and not String.ends_with?(path, "/") and
      match?({:ok, ^full}, ExAgent.Memory.Files.path(full))
  end

  defp operate("read_file", backend, path, args, _, _) do
    with {:ok, text} <- read(backend, path) do
      offset = trunc(Map.get(args, "offset", 0))
      limit = trunc(Map.get(args, "limit", 4096))
      size = byte_size(text)

      if offset > size or (offset < size and :binary.at(text, offset) in 128..191) do
        {:error, :invalid_range}
      else
        slice = binary_part(text, offset, min(limit, size - offset))

        chunk =
          case :unicode.characters_to_binary(slice) do
            {:incomplete, valid, _} -> valid
            valid when is_binary(valid) -> valid
          end

        pos = offset + byte_size(chunk)
        {:ok, %{"text" => :binary.copy(chunk), "next_offset" => if(pos < size, do: pos)}}
      end
    end
  end

  defp operate("write_file", backend, path, %{"text" => text}, _, _),
    do: put(backend, path, :any, text)

  defp operate("edit_file", backend, path, %{"old" => old, "new" => new}, _, cap) do
    with {:ok, text} <- read(backend, path),
         {:ok, updated} <- replace(text, old, new, cap.limits.file_bytes) do
      put(backend, path, text, updated)
    end
  end

  defp operate(name, {module, handle, ctx, limits} = backend, dir, args, mount, cap) do
    with {:ok, entries} <- module.entries(handle, ctx, dir, limits),
         true <-
           length(entries) <= limits.entries and
             Enum.all?(entries, fn
               {path, kind} when is_binary(path) and kind in [:file, :directory] ->
                 valid_name?(path) and (dir == "" or String.starts_with?(path, dir <> "/"))

               _ ->
                 false
             end),
         {:ok, found} <- search(name, Enum.sort(entries), dir, args["pattern"], backend, cap) do
      page(Enum.map(found, &("/" <> mount <> "/" <> &1)), cap.max_results)
    else
      false -> {:error, :scan_limit}
      error -> error
    end
  end

  defp replace(text, old, new, limit) do
    with true <- byte_size(old) in 1..limit and byte_size(new) <= limit,
         {at, n} when is_integer(at) <- :binary.match(text, old),
         :nomatch <- :binary.match(text, old, scope: {at + 1, byte_size(text) - at - 1}) do
      if byte_size(text) - n + byte_size(new) <= limit do
        {:ok,
         binary_part(text, 0, at) <> new <> binary_part(text, at + n, byte_size(text) - at - n)}
      else
        {:error, :file_limit}
      end
    else
      _ -> {:error, :expected_unique_match}
    end
  end

  @doc false
  def restore_scratch(cap, name, %{"path" => "/" <> relative} = args, pos, data) do
    case String.split(relative, "/", parts: 2) do
      [mount, path] ->
        case cap.mounts[mount] do
          {Scratch, key, :read_write} ->
            {_, files} = Map.get(data, {:scratch, key}, {nil, %{}})

            with true <- valid_name?(relative),
                 {:ok, text} <- restored_text(name, args, files, path, cap.limits),
                 {:ok, files} <- ExAgent.Workspace.Tree.put(files, path, :any, text, cap.limits) do
              {:ok, Map.put(data, {:scratch, key}, {pos, files})}
            end

          _ ->
            {:ok, data}
        end

      _ ->
        {:ok, data}
    end
  end

  def restore_scratch(_, _, _, _, data), do: {:ok, data}

  defp restored_text("write_file", %{"text" => text}, _, _, _) when is_binary(text),
    do: {:ok, text}

  defp restored_text("edit_file", %{"old" => old, "new" => new}, files, path, limits)
       when is_binary(old) and is_binary(new) do
    with {:ok, text} <- ExAgent.Workspace.Tree.read(files, path, limits),
         do: replace(text, old, new, limits.file_bytes)
  end

  defp restored_text(_, _, _, _, _), do: :error

  defp read({module, handle, ctx, limits}, path) do
    with {:ok, text} <- module.read(handle, ctx, path, limits) do
      if is_binary(text) and byte_size(text) <= limits.file_bytes and String.valid?(text),
        do: {:ok, text},
        else: {:error, :file_limit}
    end
  end

  defp put({module, handle, ctx, limits}, path, expected, text) do
    if byte_size(text) <= limits.file_bytes do
      with :ok <- module.put(handle, ctx, path, expected, text, limits), do: {:ok, "Written."}
    else
      {:error, :file_limit}
    end
  end

  defp search("ls", entries, dir, _, _, _) do
    parent = if dir == "", do: ".", else: dir
    {:ok, for({path, _kind} <- entries, Path.dirname(path) == parent, do: path)}
  end

  defp search("glob", entries, _, pattern, _, _) do
    case String.split(pattern, "*") do
      [exact] ->
        {:ok, for({p, :file} <- entries, Path.basename(p) == exact, do: p)}

      [prefix, suffix] ->
        {:ok,
         for(
           {p, :file} <- entries,
           name = Path.basename(p),
           byte_size(name) >= byte_size(prefix) + byte_size(suffix),
           String.starts_with?(name, prefix) and String.ends_with?(name, suffix),
           do: p
         )}

      _ ->
        {:error, :invalid_pattern}
    end
  end

  defp search("grep", entries, _, pattern, {module, handle, ctx, limits}, cap) do
    files = for {path, :file} <- entries, do: path

    Enum.reduce_while(files, {:ok, [], limits.total_bytes}, fn
      _, {:ok, _, 0} ->
        {:halt, {:error, :scan_limit}}

      path, {:ok, hits, remaining} ->
        bounded = %{limits | file_bytes: min(limits.file_bytes, remaining)}

        case read({module, handle, ctx, bounded}, path) do
          {:ok, text} ->
            hits = if String.contains?(text, pattern), do: [path | hits], else: hits

            if length(hits) > cap.max_results,
              do: {:halt, {:ok, hits}},
              else: {:cont, {:ok, hits, remaining - byte_size(text)}}

          {:error, :file_limit} when remaining < limits.file_bytes ->
            {:halt, {:error, :scan_limit}}

          error ->
            {:halt, error}
        end
    end)
    |> case do
      {:ok, hits, _} -> {:ok, Enum.reverse(hits)}
      {:ok, hits} -> {:ok, Enum.reverse(hits)}
      error -> error
    end
  end

  defp page(paths, max),
    do: {:ok, %{"paths" => Enum.take(paths, max), "truncated" => length(paths) > max}}
end
