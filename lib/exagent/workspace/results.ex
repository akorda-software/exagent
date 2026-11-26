defmodule ExAgent.Workspace.Results do
  @moduledoc stability: :candidate
  @moduledoc """
  Read-only mount for `ExAgent.Tool.ResultStore`. Open a known reference by
  its name. The ResultStore contract grants no enumeration authority.

  **Stability — Candidate.**
  """
  @behaviour ExAgent.Workspace.Backend
  @impl true
  def entries(_, _, _, _), do: {:error, :unlisted}
  @impl true
  def read(store, ctx, ref, limits) do
    with true <- Regex.match?(~r/\A[0-9a-f]{32}\z/, ref),
         {:ok, text} <- ExAgent.Tool.ResultStore.read(store, ctx.run_id, ref) do
      if byte_size(text) <= limits.file_bytes, do: {:ok, text}, else: {:error, :file_limit}
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _ -> {:error, :not_found}
    end
  end

  @impl true
  def put(_, _, _, _, _, _), do: {:error, :read_only}
end
