defmodule ExAgent.Workspace.Directory do
  @moduledoc stability: :candidate
  @moduledoc """
  A text workspace rooted in an existing POSIX directory. Configure it with
  `ExAgent.Workspace.directory/1`. The backend pins the root's device and inode,
  checks path components with `File.lstat/2`, and reads singly linked regular
  files. The host controls the directory tree and its parent directories.

  **Stability — Candidate.**

  Writers acquire the root's `.exagent-write-lock` directory by atomic creation.
  Under that lock a write checks the old text and quotas, closes a private
  exclusive temporary file in the destination directory and renames it into place.
  Cooperating writers on the same filesystem share this lock across VMs.
  If a writer dies abruptly, the host can remove its stale lock and temporary
  files after confirming the writer has stopped and inspecting the destination.

  POSIX pathname operations have a time-of-check/time-of-use window. A process
  that swaps path components without cooperating can defeat confinement.
  The backend requires a host-controlled tree throughout each operation.
  """
  @behaviour ExAgent.Workspace.Backend
  alias ExAgent.{Options, Workspace}
  @lock ".exagent-write-lock"

  @doc false
  def config!(root) do
    label = "Workspace.directory"
    Options.check!(match?({:unix, _}, :os.type()), label, :root, "a POSIX host")

    Options.check!(
      is_binary(root) and String.valid?(root) and not String.contains?(root, <<0>>) and
        Path.type(root) == :absolute and Path.expand(root) == root,
      label,
      :root,
      "a canonical absolute directory path"
    )

    case root_stat(root) do
      {:ok, stat} -> %{root: root, identity: identity(stat)}
      _ -> Options.invalid!(label, :root, "an existing directory with no symlink components")
    end
  end

  @impl true
  def entries(config, _, relative, limits) do
    with {:ok, path} <- resolve(config, relative),
         {:ok, _} <- directory_stat(path),
         {:ok, scan} <- inventory(path, relative, limits.entries) do
      {:ok, scan.entries}
    end
  end

  @impl true
  def read(config, _, relative, limits) do
    with {:ok, path} <- resolve_file(config, relative),
         {:ok, %File.Stat{} = stat} <- target(path),
         do: read_text(path, stat, limits.file_bytes)
  end

  @impl true
  def put(config, _, relative, expected, text, limits) do
    with true <- is_binary(text) and byte_size(text) <= limits.file_bytes and String.valid?(text),
         {:ok, _} <- resolve_file(config, relative) do
      with_lock(config, fn ->
        with {:ok, path} <- resolve_file(config, relative),
             {:ok, stat} <- existing_target(path),
             :ok <- compare(path, stat, expected, limits.file_bytes),
             {:ok, scan} <- inventory(config.root, "", limits.entries),
             :ok <- capacity(scan, stat, byte_size(text), limits) do
          replace(config, relative, path, stat, text)
        end
      end)
    else
      false -> {:error, :file_limit}
      error -> error
    end
  end

  defp resolve_file(_, ""), do: {:error, :not_file}
  defp resolve_file(config, relative), do: resolve(config, relative)

  defp resolve(config, relative) do
    with true <- relative == "" or (is_binary(relative) and Workspace.valid_name?(relative)),
         :ok <- check_root(config) do
      if relative == "" do
        {:ok, config.root}
      else
        {parents, [leaf]} = Enum.split(String.split(relative, "/"), -1)
        with {:ok, _, parent} <- walk(config.root, parents), do: {:ok, Path.join(parent, leaf)}
      end
    else
      false -> {:error, :invalid_path}
      error -> error
    end
  end

  defp check_root(config) do
    with {:ok, stat} <- root_stat(config.root) do
      if identity(stat) == config.identity, do: :ok, else: {:error, :invalid_path}
    end
  end

  defp identity(nil), do: nil
  defp identity(stat), do: {stat.major_device, stat.minor_device, stat.inode}

  defp root_stat(root) do
    [base | components] = Path.split(root)
    with {:ok, stat, _} <- walk(base, components), do: {:ok, stat}
  end

  defp walk(path, remaining) do
    with {:ok, stat} <- directory_stat(path) do
      case remaining do
        [] -> {:ok, stat, path}
        [next | rest] -> walk(Path.join(path, next), rest)
      end
    end
  end

  defp directory_stat(path) do
    case fs(File.lstat(path, time: :posix)) do
      {:ok, %{type: :directory}} = ok -> ok
      {:ok, _} -> {:error, :not_directory}
      error -> error
    end
  end

  defp target(path) do
    case fs(File.lstat(path, time: :posix)) do
      {:ok, %{type: :regular, links: 1}} = ok -> ok
      {:ok, _} -> {:error, :not_file}
      error -> error
    end
  end

  defp existing_target(path) do
    case target(path) do
      {:error, :not_found} -> {:ok, nil}
      other -> other
    end
  end

  defp read_text(_, %{size: size}, limit) when size > limit, do: {:error, :file_limit}

  defp read_text(path, stat, limit) do
    reader = fn io ->
      with {:ok, info} <- fs(:file.read_file_info(io, time: :posix)),
           %{type: :regular, links: 1} = current <- File.Stat.from_record(info),
           true <- identity(current) == identity(stat) do
        read_bytes(io, limit)
      else
        {:error, _} = error -> error
        _ -> {:error, :not_file}
      end
    end

    with {:ok, result} <- fs(File.open(path, [:read, :binary, :raw], reader)), do: result
  end

  defp read_bytes(io, limit) do
    case :file.read(io, limit) do
      :eof ->
        {:ok, ""}

      {:ok, data} ->
        with {:ok, info} <- fs(:file.read_file_info(io, time: :posix)) do
          cond do
            File.Stat.from_record(info).size > limit -> {:error, :file_limit}
            String.valid?(data) -> {:ok, data}
            true -> {:error, :not_file}
          end
        end

      error ->
        fs(error)
    end
  end

  defp compare(_, _, :any, _), do: :ok
  defp compare(_, nil, _, _), do: {:error, :conflict}

  defp compare(path, stat, expected, limit) do
    with {:ok, current} <- read_text(path, stat, limit) do
      if current == expected, do: :ok, else: {:error, :conflict}
    end
  end

  defp inventory(path, relative, limit),
    do: scan(path, relative, %{count: 0, bytes: 0, entries: []}, limit)

  defp scan(path, relative, acc, limit) do
    # Include raw POSIX filenames in the quota even when they cannot be
    # represented as model-visible UTF-8 paths.
    with {:ok, names} <- fs(:file.list_dir_all(path)) do
      names = if relative == "", do: List.delete(names, String.to_charlist(@lock)), else: names
      count = acc.count + length(names)

      if count > limit do
        {:error, :scan_limit}
      else
        Enum.reduce_while(names, {:ok, %{acc | count: count}}, fn name, {:ok, acc} ->
          name = IO.chardata_to_string(name)
          file = Path.join(path, name)

          child =
            cond do
              relative == :hidden or not Workspace.valid_name?(name) -> :hidden
              relative == "" -> name
              true -> relative <> "/" <> name
            end

          case visit(file, child, acc, limit) do
            {:ok, _} = ok -> {:cont, ok}
            error -> {:halt, error}
          end
        end)
      end
    end
  end

  defp visit(file, child, acc, limit) do
    with {:ok, stat} <- fs(File.lstat(file, time: :posix)) do
      acc = if stat.type == :regular, do: %{acc | bytes: acc.bytes + stat.size}, else: acc

      cond do
        child == :hidden and stat.type == :directory ->
          scan(file, :hidden, acc, limit)

        child == :hidden ->
          {:ok, acc}

        not Workspace.valid_name?(child) ->
          {:error, :scan_limit}

        stat.type == :directory ->
          scan(file, child, %{acc | entries: [{child, :directory} | acc.entries]}, limit)

        stat.type == :regular and stat.links == 1 ->
          {:ok, %{acc | entries: [{child, :file} | acc.entries]}}

        true ->
          {:ok, acc}
      end
    end
  end

  defp capacity(scan, stat, new_size, limits) do
    count = scan.count + if(stat, do: 0, else: 1)
    bytes = scan.bytes + new_size - if(stat, do: stat.size, else: 0)

    if count <= limits.entries and bytes <= limits.total_bytes,
      do: :ok,
      else: {:error, :file_limit}
  end

  defp with_lock(config, fun) do
    lock = Path.join(config.root, @lock)

    case File.mkdir(lock) do
      :ok ->
        try do
          fun.()
        after
          if check_root(config) == :ok, do: File.rmdir(lock)
        end

      {:error, :eexist} ->
        {:error, :conflict}

      error ->
        fs(error)
    end
  end

  defp replace(config, relative, path, previous, text) do
    tmp =
      Path.join(Path.dirname(path), ".exagent-" <> Base.encode16(:crypto.strong_rand_bytes(16)))

    with {:ok, io} <- fs(File.open(tmp, [:write, :exclusive, :binary, :raw])) do
      try do
        written = with :ok <- fs(File.chmod(tmp, 0o600)), do: fs(:file.write(io, text))
        closed = fs(File.close(io))

        with :ok <- written,
             :ok <- closed,
             {:ok, ^path} <- resolve_file(config, relative),
             {:ok, current} <- existing_target(path),
             true <- identity(current) == identity(previous) do
          case File.rename(tmp, path) do
            :ok -> :ok
            {:error, _} -> {:unknown, :result_unconfirmed}
          end
        else
          false -> {:error, :conflict}
          error -> error
        end
      after
        if match?({:ok, ^path}, resolve_file(config, relative)), do: File.rm(tmp)
      end
    end
  end

  defp fs({:error, :enoent}), do: {:error, :not_found}
  defp fs({:error, :enotdir}), do: {:error, :not_directory}
  defp fs({:error, _}), do: {:error, :unavailable}
  defp fs(result), do: result
end
