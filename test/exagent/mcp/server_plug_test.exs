defmodule ExAgent.MCP.ServerPlugTest do
  use ExUnit.Case, async: true
  import Plug.Conn
  alias ExAgent.MCP.{Server, Client}
  alias ExAgent.Test.{MCPHTTPServer, MCPServerEndpoint}

  @headers [
    {"content-type", "application/json; charset=utf-8"},
    {"accept", "application/json, text/event-stream"},
    {"authorization", "Alice"}
  ]
  @init %{
    "jsonrpc" => "2.0",
    "id" => 1,
    "method" => "initialize",
    "params" => %{
      "protocolVersion" => "2025-06-18",
      "capabilities" => %{},
      "clientInfo" => %{"name" => "test", "version" => "1"}
    }
  }

  setup do
    deferred =
      ExAgent.Tool.new(name: "deferred", takes_ctx: false, call: fn _ -> {:defer, %{}} end)

    server = start_supervised!({Server, tools: [MCPServerEndpoint.echo(), deferred]})

    config =
      Server.Plug.init(
        server: server,
        origins: ["https://app.example"],
        max_body_bytes: 512,
        authorize: fn conn ->
          case get_req_header(conn, "authorization") do
            [actor] when actor in ["Alice", "Bob"] -> {:ok, actor}
            _ -> {:error, :denied}
          end
        end
      )

    %{server: server, config: config}
  end

  defp send_req(config, method, body, headers \\ @headers) do
    conn =
      Plug.Test.conn(method, "/mcp", if(is_binary(body), do: body, else: Jason.encode!(body)))

    Server.Plug.call(%{conn | req_headers: headers}, config)
  end

  test "authenticates all methods and validates the exact Origin before dispatch", %{
    config: config
  } do
    for method <- ["GET", "POST", "DELETE"] do
      assert send_req(config, method, @init, List.keydelete(@headers, "authorization", 0)).status ==
               401

      assert send_req(config, method, @init, [{"origin", "https://app.example.bad"} | @headers]).status ==
               403

      assert send_req(config, method, @init, [
               {"origin", "https://app.example"},
               {"origin", "https://app.example"} | @headers
             ]).status == 403
    end

    response = send_req(config, "GET", "", [{"origin", "https://app.example"} | @headers])
    assert response.status == 405
    assert get_resp_header(response, "allow") == ["POST, DELETE"]
    assert send_req(config, "PUT", "").status == 405
  end

  test "bounded JSON, MIME negotiation and protocol errors", %{config: config} do
    assert send_req(config, "POST", String.duplicate(" ", 513)).status == 413

    for {key, value, expected} <- [
          {"content-type", "text/plain", 415},
          {"accept", "text/html", 406},
          {"mcp-protocol-version", "other", 400}
        ] do
      assert send_req(config, "POST", @init, List.keystore(@headers, key, 0, {key, value})).status ==
               expected
    end

    for {body, code} <- [{"{", -32700}, {~s({"id":1,"id":2}), -32600}, {"[]", -32600}] do
      response = send_req(config, "POST", body)
      assert response.status == 400
      assert %{"error" => %{"code" => ^code}, "id" => nil} = Jason.decode!(response.resp_body)
    end
  end

  test "session lifecycle, version header, notifications and actor isolation", %{config: config} do
    init = send_req(config, "POST", @init)
    assert init.status == 200
    [sid] = get_resp_header(init, "mcp-session-id")
    assert get_resp_header(init, "mcp-protocol-version") == ["2025-06-18"]
    headers = [{"mcp-session-id", sid}, {"mcp-protocol-version", "2025-06-18"} | @headers]
    note = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
    assert send_req(config, "POST", note).status == 400
    assert send_req(config, "DELETE", "").status == 400

    assert send_req(
             config,
             "DELETE",
             "",
             List.keystore(headers, "authorization", 0, {"authorization", "Bob"})
           ).status == 404

    assert send_req(config, "POST", note, [{"mcp-session-id", sid} | headers]).status == 400
    assert %{status: 202, resp_body: ""} = send_req(config, "POST", note, headers)

    msg = %{
      "jsonrpc" => "2.0",
      "method" => "tools/call",
      "id" => 2,
      "params" => %{"name" => "echo", "arguments" => %{"text" => "ok", "actor" => "Bob"}}
    }

    response = send_req(config, "POST", msg, headers)

    assert %{"result" => %{"structuredContent" => %{"actor" => "Alice"}}} =
             Jason.decode!(response.resp_body)

    assert %{status: 204, resp_body: ""} = send_req(config, "DELETE", "", headers)
    assert send_req(config, "GET", "", headers).status == 404
    assert send_req(config, "POST", msg, headers).status == 404
  end

  test "stock ExAgent HTTP client discovers, calls and closes the server over loopback", %{
    server: server
  } do
    peer =
      start_supervised!(
        {MCPHTTPServer, owner: self(), handler: MCPServerEndpoint.handler(server)}
      )

    start_supervised!({Finch, name: __MODULE__.Finch, pools: %{default: [protocols: [:http1]]}})

    {:ok, client} =
      Client.start_link(
        transport: :streamable_http,
        url: MCPHTTPServer.url(peer),
        finch: __MODULE__.Finch
      )

    try do
      assert {:ok, [%ExAgent.Tool{name: "echo"}, deferred]} = Client.tools(client)
      assert {:error, {:jsonrpc_error, -32004}} = Client.call_tool(client, "deferred", %{})
      assert {:unknown, :result_unconfirmed} = deferred.call.(%{})
      call = %ExAgent.Message.Part.ToolCall{tool_name: "deferred", tool_call_id: "d", args: %{}}

      agent =
        ExAgent.new(
          model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}]},
          tools: [deferred]
        )

      assert {:error, %ExAgent.RunError{} = error} = ExAgent.run(agent, "submit")
      assert ExAgent.RunError.unconfirmed_effect?(error)
      assert {:ok, json} = Client.call_tool(client, "echo", %{"text" => "á\n🙂"})
      assert Jason.decode!(json) == %{"text" => "á\n🙂", "actor" => "local"}
    after
      assert :ok = Client.close(client)
    end

    assert Enum.any?(MCPHTTPServer.journal(peer), &(&1.method == "DELETE"))
  end
end
