defmodule ExAgent.MCP.AuthorizationSDKProbe do
  use ExUnit.Case
  alias ExAgent.MCP.Client

  @principal %{"id" => "local-probe", "version" => "1"}

  test "the official SDK challenges authentication and scope before a rotated call succeeds" do
    peer =
      Port.open({:spawn_executable, Path.expand(System.fetch_env!("MCP_SDK_PYTHON"))}, [
        :binary,
        :use_stdio,
        :exit_status,
        :stderr_to_stdout,
        {:line, 4_096},
        args: ["-B", Path.join(__DIR__, "authorization_peer.py")]
      ])

    try do
      url = await_ready(peer)
      metadata = String.replace_suffix(url, "/mcp", "/.well-known/oauth-protected-resource/mcp")
      pool = __MODULE__.Finch
      start_supervised!({Finch, name: pool, pools: %{default: [protocols: [:http1]]}})

      credentials = start_supervised!({Agent, fn -> [] end})

      opts = [
        transport: :streamable_http,
        protocol_version: "2025-06-18",
        url: url,
        headers_provider: fn _ -> {:ok, @principal, Agent.get(credentials, & &1)} end
      ]

      assert {:error,
              {:authorization_required,
               %{resource_metadata: ^metadata, scope: nil, error: "invalid_token"}}} =
               Client.start_link(opts)

      assert {:ok, %{status: 200, body: body}} = Finch.request(Finch.build(:get, metadata), pool)

      assert %{
               "resource" => ^url,
               "authorization_servers" => ["https://issuer.example.test"],
               "scopes_supported" => ["notes:read"]
             } = Jason.decode!(body)

      rotate(credentials, "local-authorized")
      assert {:ok, client} = Client.start_link(opts)
      assert {:ok, [tool]} = Client.tools(client)
      assert tool.name == "echo"

      rotate(credentials, "local-limited")

      assert {:error,
              {:authorization_required,
               %{resource_metadata: ^metadata, scope: nil, error: "insufficient_scope"}}} =
               Client.call_tool(client, "echo", %{"text" => "SDK"})

      rotate(credentials, "local-authorized")
      assert {:ok, "SDK"} = Client.call_tool(client, "echo", %{"text" => "SDK"})
      assert :ok = Client.close(client)

      assert Port.command(peer, "\n")
      assert_receive {^peer, {:exit_status, 0}}, 5_000
    after
      if Port.info(peer), do: Port.close(peer)
    end
  end

  defp await_ready(peer) do
    receive do
      {^peer, {:data, {:eol, "READY " <> url}}} -> url
      {^peer, {:exit_status, status}} -> flunk("MCP SDK peer exited with status #{status}")
    after
      5_000 -> flunk("MCP SDK peer did not become ready")
    end
  end

  defp rotate(credentials, token) do
    Agent.update(credentials, fn _ -> [{"authorization", "Bearer " <> token}] end)
  end
end
