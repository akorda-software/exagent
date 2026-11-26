defmodule ExAgent.Workspace.Memory do
  @moduledoc stability: :candidate
  @moduledoc """
  Mount an existing `ExAgent.Memory` scope. Both interfaces see the same files.
  Configure it with `ExAgent.Workspace.memory/2`.

  **Stability — Candidate.**
  """
  @behaviour ExAgent.Workspace.Backend
  alias ExAgent.{Memory, Workspace.Tree}

  @impl true
  def entries(config, ctx, dir, limits) do
    with {:ok, files} <- files(config, ctx, limits), do: Tree.entries(files, dir, limits)
  end

  @impl true
  def read(config, ctx, path, limits) do
    with {:ok, files} <- files(config, ctx, limits), do: Tree.read(files, path, limits)
  end

  defp files({memory, scope}, ctx, limits) do
    with {:ok, scope} <- Memory.resolve_scope(scope, ctx),
         {:ok, files} <- Memory.files(memory, scope),
         true <- map_size(files) <= limits.entries do
      {:ok, relative(files)}
    else
      false -> {:error, :scan_limit}
      _ -> {:error, :unavailable}
    end
  end

  @impl true
  def put({memory, selector}, ctx, path, expected, text, limits) do
    with {:ok, scope} <- Memory.resolve_scope(selector, ctx) do
      Memory.transact(memory, scope, fn files ->
        with true <- map_size(files) <= limits.entries,
             {:ok, updated} <- Tree.put(relative(files), path, expected, text, limits) do
          {:write, Map.put(files, "/memories/" <> path, Map.fetch!(updated, path)), "Written."}
        else
          false -> {:reject, :scan_limit}
          {:error, reason} -> {:reject, reason}
        end
      end)
      |> case do
        {:ok, {:ok, _}} ->
          :ok

        {:unavailable, {:unknown, _}} ->
          {:unknown, :result_unconfirmed}

        {:busy, _} ->
          {:error, :conflict}

        {:rejected, error} ->
          error

        _ ->
          {:error, :unavailable}
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  defp relative(files), do: Map.new(files, fn {"/memories/" <> path, text} -> {path, text} end)
end
