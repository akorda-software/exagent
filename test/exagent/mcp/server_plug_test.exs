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
          {"accept", "application/json, text/event-stream;q=0", 406},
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

  test "an escaped quote in a media parameter preserves the following weight", %{config: config} do
    accept = ~S(application/json; profile="screen 8\""; q=0, text/event-stream)
    headers = List.keystore(@headers, "accept", 0, {"accept", accept})
    assert send_req(config, "POST", @init, headers).status == 406
  end

  test "commas inside quoted parameters do not offer a media type or hide its weight", %{
    config: config
  } do
    for accept <- [
          ~S(application/json; profile="one, text/event-stream, two"),
          ~S(application/json, text/event-stream; profile="one, two"; q=0),
          ~S(application/json, text/event-stream; profile="unfinished),
          ~S(application/json; profile="one\", two"; q=0, text/event-stream),
          ~S(application/json; profile="one\\", text/event-stream; q=0)
        ] do
      headers = List.keystore(@headers, "accept", 0, {"accept", accept})
      response = send_req(config, "POST", @init, headers)
      assert response.status == 406, accept
      assert get_resp_header(response, "mcp-session-id") == []
    end

    for accept <- [
          ~S(application/json; profile="one\", two"; q=0.75, text/event-stream),
          ~S(application/json; profile="screen 8\"; q=0"; q=1, text/event-stream),
          ~S(application/json; profile="one\\", text/event-stream; q=1)
        ] do
      headers = List.keystore(@headers, "accept", 0, {"accept", accept})
      assert send_req(config, "POST", @init, headers).status == 200
    end
  end

  test "a full HTTP weight can end at the decimal point across Accept fields", %{config: config} do
    headers = [
      {"accept", ~S(application/json; profile="one, two"; q=0.5)},
      {"accept", "text/event-stream; q=1."}
      | List.keydelete(@headers, "accept", 0)
    ]

    assert send_req(config, "POST", @init, headers).status == 200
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

    assert ["application/json" <> _] = get_resp_header(response, "content-type")

    assert %{"result" => %{"structuredContent" => %{"actor" => "Alice"}}} =
             Jason.decode!(response.resp_body)

    assert %{status: 204, resp_body: ""} = send_req(config, "DELETE", "", headers)
    assert send_req(config, "GET", "", headers).status == 404
    assert send_req(config, "POST", msg, headers).status == 404
  end

  defp messages(conn) do
    for "event: message\ndata: " <> json <- String.split(conn.resp_body, "\n\n", trim: true),
        do: Jason.decode!(json)
  end

  defmodule ChunkObserver do
    defdelegate send_chunked(state, status, headers), to: Plug.Adapters.Test.Conn
    defdelegate read_req_body(state, opts), to: Plug.Adapters.Test.Conn

    def chunk(state, data) do
      "event: message\ndata: " <> json = IO.iodata_to_binary(data)
      send(state.observer, {:chunk, Jason.decode!(json)})
      Plug.Adapters.Test.Conn.chunk(state, data)
    end
  end

  test "a running tool emits coalesced content-free progress before cancellation" do
    parent = self()

    slow =
      ExAgent.Tool.new(
        name: "wait",
        call: fn ctx, _ ->
          send(parent, {:running, self()})

          receive do
            :advance ->
              :ok = ExAgent.RunContext.emit(ctx, "PRIVATE-LABEL", %{"secret" => "PRIVATE-DATA"})
          end

          Process.sleep(:infinity)
        end
      )

    server = start_supervised!({Server, tools: [slow]}, id: :slow)
    config = Server.Plug.init(server: server, authorize: fn _ -> {:ok, :alice} end)
    [sid] = get_resp_header(send_req(config, "POST", @init), "mcp-session-id")
    headers = [{"mcp-session-id", sid} | @headers]

    send_req(
      config,
      "POST",
      %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
      headers
    )

    msg = %{
      "jsonrpc" => "2.0",
      "method" => "tools/call",
      "id" => 9,
      "params" => %{"name" => "wait", "_meta" => %{"progressToken" => "p"}}
    }

    task =
      Task.async(fn ->
        conn = Plug.Test.conn("POST", "/mcp", Jason.encode!(msg))
        {_, state} = conn.adapter

        Server.Plug.call(
          %{
            conn
            | req_headers: headers,
              adapter: {ChunkObserver, Map.put(state, :observer, parent)}
          },
          config
        )
      end)

    assert_receive {:running, worker}, 2000
    assert_receive {:chunk, _}, 2000
    send(worker, :advance)
    # Observe the count of invocation + emit while the tool is still blocked.
    assert_receive {:chunk,
                    %{
                      "method" => "notifications/progress",
                      "params" => %{"progress" => 2, "progressToken" => "p"}
                    }},
                   2000

    cancel = %{
      "jsonrpc" => "2.0",
      "method" => "notifications/cancelled",
      "params" => %{"requestId" => 9}
    }

    assert send_req(config, "POST", cancel, headers).status == 202
    response = Task.await(task)
    refute response.resp_body =~ "PRIVATE"
    assert Enum.all?(messages(response), &(&1["method"] == "notifications/progress"))
    refute Process.alive?(worker)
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
      args = %{"text" => "á\n🙂"}
      expected = Map.put(args, "actor", "local")
      assert {:ok, before_discovery} = Client.call_tool(client, "echo", args)
      assert Jason.decode!(before_discovery) == expected

      assert {:ok,
              [%ExAgent.Tool{name: "echo", result_schema: %{"type" => "object"}} = echo, deferred]} =
               Client.tools(client)

      assert {:error, :result_unconfirmed} = Client.call_tool(client, "deferred", %{})
      assert {:unknown, :result_unconfirmed} = deferred.call.(%{})
      call = %ExAgent.Message.Part.ToolCall{tool_name: "deferred", tool_call_id: "d", args: %{}}

      agent =
        ExAgent.new(
          model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}]},
          tools: [deferred]
        )

      assert {:error, %ExAgent.RunError{} = error} = ExAgent.run(agent, "submit")
      assert ExAgent.RunError.unconfirmed_effect?(error)

      assert {:ok, ^before_discovery} = Client.call_tool(client, "echo", args)
      assert {:ok, ^expected} = echo.call.(args)

      document = String.duplicate("a", 70_000)

      assert {:ok, text} =
               Client.call_tool(client, "echo", %{"text" => document})

      assert %{"text" => ^document} = Jason.decode!(text)
    after
      assert :ok = Client.close(client)
    end

    assert Enum.any?(MCPHTTPServer.journal(peer), &(&1.method == "DELETE"))
  end

  test "a legacy mount returns HTTP 503 for an absent owner and preserves the unconfirmed wire code",
       %{
         config: config
       } do
    call = %{@init | "method" => "tools/call", "params" => %{"name" => "echo"}}
    headers = [{"mcp-session-id", "fixture"} | @headers]

    for address <- [__MODULE__.MissingOwner, {:via, Registry, {__MODULE__.Absent, :mcp}}] do
      dead = %{config | server: address}
      assert send_req(dead, "POST", @init).status == 503
      assert send_req(dead, "POST", call, headers).status == 503
      assert send_req(dead, "GET", "", headers).status == 503
      assert send_req(dead, "DELETE", "", headers).status == 503
    end

    for {method, request} <- [{"POST", @init}, {"POST", call}, {"DELETE", ""}] do
      owner =
        spawn(fn ->
          receive do
            {:"$gen_call", _, _} -> exit(:noproc)
          end
        end)

      response = send_req(%{config | server: owner}, method, request, headers)

      if method == "POST" do
        assert response.status == 200
        assert %{"id" => 1, "error" => %{"code" => -32004}} = Jason.decode!(response.resp_body)
      else
        assert response.status == 500
      end
    end
  end
end
