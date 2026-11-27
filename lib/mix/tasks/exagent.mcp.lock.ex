defmodule Mix.Tasks.Exagent.Mcp.Lock do
  use Mix.Task

  @shortdoc "Capture the negotiated tool declarations of an MCP endpoint"
  @moduledoc stability: :candidate
  @moduledoc """
  Capture a live MCP catalogue in `priv/exagent/mcp/<endpoint>.lock.json`.

  **Stability — Candidate.**

      mix exagent.mcp.lock inventory

  Under the host application, configure `:exagent_mcp_lock` as a map from
  endpoint IDs to unpinned `ExAgent.MCP.Client.start_link/1` options or MFAs
  that return those options. The task opens the configured transport to
  negotiate and list tools. An HTTP Finch name without a running pool is
  started locally with HTTP/1 settings for the capture. The host application
  itself stays stopped.

  Review the declarations before deploying. Use
  `mix exagent.doctor --check-mcp-lock` to verify the files offline.
  """

  alias ExAgent.Mix.MCPLock

  @impl true
  def run([endpoint]) do
    app = Mix.Project.config()[:app] || Mix.raise("Run this task in a consumer Mix project.")
    Mix.Task.run("compile")

    case MCPLock.write(app, endpoint) do
      {:ok, path} -> Mix.shell().info("Recorded #{path}")
      {:error, reason} -> Mix.raise(MCPLock.action(reason))
    end
  end

  def run(_), do: Mix.raise("Use mix exagent.mcp.lock ENDPOINT.")
end
