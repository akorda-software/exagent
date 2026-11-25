defmodule ExAgent.MCP.ServerSDKProbe do
  use ExUnit.Case
  alias ExAgent.MCP.Server
  alias ExAgent.Test.{MCPHTTPServer, MCPServerEndpoint}

  test "official Python SDK client uses the ExAgent server" do
    echo = %{MCPServerEndpoint.echo() | requires_approval: true}

    server =
      start_supervised!(
        {Server,
         tools: [echo],
         elicitation: true,
         resources: [%{name: "Note", uri: "memo:note", text: "offline"}],
         prompts: [%{name: "review", messages: [%{role: "user", text: "Review."}]}]}
      )

    peer =
      start_supervised!(
        {MCPHTTPServer, owner: self(), handler: MCPServerEndpoint.handler(server)}
      )

    python = Path.expand(System.fetch_env!("MCP_SDK_PYTHON"))

    {output, code} =
      System.cmd(python, [Path.join(__DIR__, "server_client.py"), MCPHTTPServer.url(peer)],
        stderr_to_stdout: true,
        env: [
          {"NO_PROXY", "127.0.0.1"},
          {"no_proxy", "127.0.0.1"},
          {"PYTHONDONTWRITEBYTECODE", "1"}
        ]
      )

    assert code == 0, output
    journal = MCPHTTPServer.journal(peer)
    assert Enum.any?(journal, &(&1.method == "DELETE"))

    assert Enum.any?(
             journal,
             &(&1.json["method"] == "tools/call" and
                 &1.headers["mcp-protocol-version"] == "2025-06-18")
           )
  end
end
