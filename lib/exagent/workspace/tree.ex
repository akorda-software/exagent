defmodule ExAgent.Workspace.Tree do
  @moduledoc false

  # Scratch and Memory use the same implicit-directory, bounded-tree contract.
  def entries(files, dir, limits) do
    prefix = if dir == "", do: "", else: dir <> "/"

    cond do
      map_size(files) > limits.entries ->
        {:error, :scan_limit}

      Map.has_key?(files, dir) ->
        {:error, :not_directory}

      true ->
        entries =
          for {path, _} <- files, String.starts_with?(path, prefix), reduce: %{} do
            acc -> parents(Map.put(acc, path, :file), Path.dirname(path), dir)
          end

        cond do
          map_size(entries) > limits.entries -> {:error, :scan_limit}
          entries == %{} and dir != "" -> {:error, :not_found}
          true -> {:ok, Map.to_list(entries)}
        end
    end
  end

  defp parents(acc, dir, dir), do: acc
  defp parents(acc, ".", _), do: acc

  defp parents(acc, path, root),
    do: parents(Map.put(acc, path, :directory), Path.dirname(path), root)

  def read(files, path, limits) do
    case Map.fetch(files, path) do
      {:ok, text} when byte_size(text) <= limits.file_bytes -> {:ok, text}
      {:ok, _} -> {:error, :file_limit}
      :error -> {:error, :not_found}
    end
  end

  def put(files, path, expected, text, limits) do
    with true <- expected == :any or Map.get(files, path) === expected,
         false <-
           Enum.any?(
             Map.keys(files),
             &(String.starts_with?(path, &1 <> "/") or String.starts_with?(&1, path <> "/"))
           ) do
      updated =
        Map.put(
          files,
          ExAgent.Retention.detach_binary(path),
          ExAgent.Retention.detach_binary(text)
        )

      with {:ok, _} <- entries(updated, "", limits) do
        if byte_size(text) <= limits.file_bytes and
             Enum.reduce(updated, 0, fn {_, value}, n -> n + byte_size(value) end) <=
               limits.total_bytes, do: {:ok, updated}, else: {:error, :file_limit}
      end
    else
      false -> {:error, :conflict}
      true -> {:error, :not_file}
    end
  end
end
