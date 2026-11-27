defmodule MCPToolScoreTest do
  use ExUnit.Case, async: true

  alias ExAgent.MCP.Server
  alias Example.MCPCatalog

  test "advertises and enforces input and output schemas for the tool" do
    server = start_supervised!(MCPCatalog.child_spec())
    actor = "scorecard-user"

    params = %{
      "protocolVersion" => "2025-06-18",
      "capabilities" => %{},
      "clientInfo" => %{"name" => "skills-scorecard", "version" => "1"}
    }

    assert {:ok, session, %{"result" => %{"protocolVersion" => "2025-06-18"}}} =
             Server.handle(server, nil, request("initialize", 1, params), actor)

    assert {:ok, ^session, nil} =
             Server.handle(
               server,
               session,
               %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
               actor
             )

    schema = %{
      "type" => "object",
      "required" => ["text"],
      "properties" => %{"text" => %{"type" => "string"}}
    }

    assert {:ok, ^session, %{"result" => %{"tools" => [echo]}}} =
             Server.handle(server, session, request("tools/list", 2), actor)

    assert %{"name" => "echo", "inputSchema" => input, "outputSchema" => output} = echo
    for actual <- [input, output], do: assert(Map.take(actual, Map.keys(schema)) == schema)

    assert {:ok, ^session,
            %{"result" => %{"structuredContent" => %{"text" => "offline"}, "isError" => false}}} =
             Server.handle(server, session, call(3, "offline"), actor)

    assert {:ok, ^session, %{"result" => %{"isError" => true} = error}} =
             Server.handle(server, session, call(4, 42), actor)

    refute Map.has_key?(error, "structuredContent")
  end

  defp request(method, id, params \\ %{}),
    do: %{"jsonrpc" => "2.0", "method" => method, "id" => id, "params" => params}

  defp call(id, text),
    do: request("tools/call", id, %{"name" => "echo", "arguments" => %{"text" => text}})
end
