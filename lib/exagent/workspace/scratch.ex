defmodule ExAgent.Workspace.Scratch do
  @moduledoc stability: :candidate
  @moduledoc """
  Per-node scratch files for runs and streams. The execution scope owns its
  ETS table and deletes it when the node closes. A durable attempt reconstructs
  the files from confirmed tool data when the node resumes.

  **Stability — Candidate.**
  """
  @behaviour ExAgent.Workspace.Backend
  alias ExAgent.{WorkingData, Workspace.Tree}

  @impl true
  def entries(key, ctx, dir, limits) do
    with {:ok, files} <- WorkingData.get(ctx, {:scratch, key}, %{}),
         do: Tree.entries(files, dir, limits)
  end

  @impl true
  def read(key, ctx, path, limits) do
    with {:ok, files} <- WorkingData.get(ctx, {:scratch, key}, %{}),
         do: Tree.read(files, path, limits)
  end

  @impl true
  def put(key, ctx, path, expected, text, limits) do
    # Workspace writes have exclusive scheduling within this run node.
    with {:ok, files} <- WorkingData.get(ctx, {:scratch, key}, %{}),
         {:ok, updated} <- Tree.put(files, path, expected, text, limits) do
      WorkingData.put(ctx, {:scratch, key}, updated)
    end
  end
end
