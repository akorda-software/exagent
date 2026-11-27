defmodule ExAgent.MCP.ModernHTTPTest do
  use ExUnit.Case, async: true
  import Plug.Conn, only: [get_resp_header: 2, get_req_header: 2]

  alias ExAgent.MCP.{Client, Modern, Server}
  alias ExAgent.Test.MCPHTTPServer, as: HTTPPeer
  alias ExAgent.Tool

  @version "2026-07-28"
  @protocol_key "io.modelcontextprotocol/protocolVersion"
  @caps "io.modelcontextprotocol/clientCapabilities"
  @media [
    {"content-type", "application/json"},
    {"accept", "application/json, text/event-stream"}
  ]

  setup do
    owner = self()

    echo =
      Tool.new(
        name: "echo",
        parameters_json_schema: %{
          type: "object",
          properties: %{
            nested: %{
              type: "object",
              properties: %{selector: %{type: "integer", "x-mcp-header": "Selector"}}
            },
            value: %{type: "string", "x-mcp-header": "Greeting"}
          }
        },
        call: fn ctx, args ->
          send(owner, {:invoked, ctx.deps, args, self()})

          if Map.has_key?(args, "hold") do
            receive do
              :finish -> ctx.deps
            end
          else
            ctx.deps
          end
        end
      )

    opts = [
      max_calls_per_minute: 1,
      page_size: 1,
      elicitation: true,
      tools: [echo, %{echo | name: "approve", requires_approval: true}],
      resources: [%{name: "Note", uri: "memo:note", text: "offline"}],
      prompts: [%{name: "visión", messages: [%{role: "user", text: "Review."}]}]
    ]

    replicas =
      for id <- [:first, :second] do
        start_supervised!({Server, opts}, id: id)
      end

    %{replicas: replicas, configs: Enum.map(replicas, &plug_options/1)}
  end

  test "a malformed param header declaration identifies the tool before starting a catalogue" do
    for {property, reason} <- [
          {%{"type" => "string", "x-mcp-header" => true}, "nonempty HTTP token suffix"},
          {%{"type" => "number", "x-mcp-header" => "order"}, "string, integer or boolean"},
          {%{"type" => "array", "items" => %{"type" => "integer", "x-mcp-header" => "order"}},
           "property reached through properties"}
        ] do
      tool =
        Tool.new(
          name: "order_total",
          parameters_json_schema: %{"type" => "object", "properties" => %{"order" => property}},
          call: fn _, _ -> flunk("startup must not dispatch the tool") end
        )

      error = assert_raise ArgumentError, fn -> Server.start_link(tools: [tool]) end
      assert error.message =~ ~s(x-mcp-header in tool "order_total")
      assert error.message =~ reason
    end
  end

  test "authenticates each POST across replicas without a handshake or session", context do
    [first, second] = context.configs
    request = request("tools/call", %{"name" => "echo", "arguments" => %{"actor" => "Mallory"}})
    routing = routing("tools/call", "echo")
    session = [{"mcp-session-id", "foreign"}, {"last-event-id", "obsolete"}]

    reply = post(first, request, routing ++ session)
    assert {%{"result" => %{"resultType" => "complete"}}, 200} = json(reply)
    assert get_resp_header(reply, "mcp-session-id") == []
    assert get_resp_header(reply, "cache-control") == ["no-store"]
    assert_receive {:invoked, "Alice", %{"actor" => "Mallory"}, _}

    {body, 200} = second |> post(request, routing, "Bob") |> json()
    assert text(body) == "Bob"
    assert_receive {:invoked, "Bob", _, _}

    {body, 200} = first |> post(request, routing) |> json()
    assert text(body) == "Alice"
    assert_receive {:invoked, "Alice", _, _}

    assert post(first, request, routing, "expired").status == 401
    assert post(first, request, [{"origin", "https://foreign.example"} | routing]).status == 403
    refute_received {:invoked, _, _, _}

    for method <- ["GET", "DELETE"] do
      reply = Server.Plug.call(Plug.Test.conn(method, "/mcp") |> authorize("Alice"), first)
      assert reply.status == 405
      assert get_resp_header(reply, "allow") == ["POST"]
    end

    for replica <- context.replicas do
      assert %{sessions: %{}, pending: %{}} = :sys.get_state(replica)
    end
  end

  test "discovery, pagination and catalogue reads can land on different replicas", context do
    [first, second] = context.configs

    assert {%{
              "result" => %{
                "supportedVersions" => [@version],
                "capabilities" => caps,
                "ttlMs" => 0,
                "cacheScope" => "private"
              }
            }, 200} =
             first |> post(request("server/discover"), routing("server/discover")) |> json()

    assert caps == %{"tools" => %{}, "resources" => %{}, "prompts" => %{}}

    assert {%{
              "result" => %{
                "tools" => [%{"name" => "echo"}],
                "nextCursor" => cursor,
                "ttlMs" => 0,
                "cacheScope" => "private"
              }
            }, 200} =
             second |> post(request("tools/list"), routing("tools/list")) |> json()

    assert {%{"result" => %{"tools" => [%{"name" => "approve"}]} = result}, 200} =
             first
             |> post(request("tools/list", %{"cursor" => cursor}), routing("tools/list"))
             |> json()

    refute Map.has_key?(result, "nextCursor")

    for {method, key, value, result_key} <- [
          {"resources/read", "uri", "memo:note", "contents"},
          {"prompts/get", "name", "visión", "messages"}
        ] do
      assert {%{"result" => %{^result_key => [_]}}, 200} =
               second
               |> post(request(method, %{key => value}), routing(method, encoded(value)))
               |> json()
    end

    assert_error(
      second,
      request("resources/read", %{"uri" => "memo:absent"}),
      routing("resources/read", "memo:absent"),
      400,
      -32602
    )

    assert_error(second, request("tasks/get"), routing("tasks/get"), 404, -32601)
    assert_error(second, request("ping"), routing("ping"), 404, -32601)
  end

  test "rejects route mismatches, unexpected client replies and unsupported versions", context do
    [config | _] = context.configs

    request =
      request("tools/call", %{"name" => "echo", "arguments" => %{"nested" => %{"selector" => 42}}})

    valid = [{"mcp-param-selector", "42.0"} | routing("tools/call", "echo")]

    for headers <- [
          List.keydelete(valid, "mcp-method", 0),
          List.keystore(valid, "mcp-method", 0, {"mcp-method", "tools/list"}),
          List.keydelete(valid, "mcp-protocol-version", 0),
          List.keystore(valid, "mcp-protocol-version", 0, {"mcp-protocol-version", "2025-06-18"}),
          List.keydelete(valid, "mcp-name", 0),
          [{"mcp-name", "echo"} | valid],
          List.keystore(valid, "mcp-name", 0, {"mcp-name", "=?base64?="}),
          List.keydelete(valid, "mcp-param-selector", 0),
          List.keystore(valid, "mcp-param-selector", 0, {"mcp-param-selector", "42.001"}),
          [{"mcp-param-selector", "42"} | valid],
          [{"mcp-param-foreign", "rogue"} | valid]
        ] do
      assert_error(config, request, headers, 400, -32020)
    end

    assert_error(
      config,
      update_in(request, ["params", "_meta"], &Map.delete(&1, @caps)),
      valid,
      400,
      -32602
    )

    assert_error(
      config,
      put_in(request, ["params", "requestState"], "unsolicited"),
      valid,
      400,
      -32602
    )

    assert_error(config, Map.delete(request, "id"), valid, 400, -32600)

    rounded =
      request
      |> Jason.encode!()
      |> String.replace(~s("selector":42), ~s("selector":42.0000000000000001))

    assert_error(config, rounded, valid, 400, -32602)

    unsupported = put_in(request, ["params", "_meta", @protocol_key], "2030-01-01")

    headers =
      List.keystore(valid, "mcp-protocol-version", 0, {"mcp-protocol-version", "2030-01-01"})

    assert {%{
              "error" => %{
                "code" => -32022,
                "data" => %{"requested" => "2030-01-01", "supported" => [@version]}
              }
            }, 400} =
             config |> post(unsupported, headers) |> json()

    refute_received {:invoked, _, _, _}

    assert {%{"result" => %{"resultType" => "complete"}}, 200} =
             config |> post(request, valid) |> json()

    assert_receive {:invoked, "Alice", %{"nested" => %{"selector" => 42}}, _}
  end

  test "request IDs are scoped to the POST and legacy approval cannot authorize a modern call",
       context do
    [config | _] = context.configs
    request = request("tools/call", %{"name" => "echo", "arguments" => %{"hold" => true}})
    headers = routing("tools/call", "echo")

    first = Task.async(fn -> post(config, request, headers) end)
    assert_receive {:invoked, "Alice", _, first_worker}, 1_000
    second = Task.async(fn -> post(config, request, headers) end)
    assert_receive {:invoked, "Alice", _, second_worker}, 1_000
    refute first_worker == second_worker
    send(first_worker, :finish)
    send(second_worker, :finish)
    assert Task.await(first).status == 200
    assert Task.await(second).status == 200

    ask =
      request("tools/call", %{"name" => "approve"})
      |> put_in(["params", "_meta", @caps], %{"elicitation" => %{"form" => %{}}})

    assert {%{"result" => %{"resultType" => "complete", "isError" => true}}, 200} =
             config |> post(ask, routing("tools/call", "approve")) |> json()

    refute_received {:invoked, _, _, _}
  end

  test "the modern client rejects a nonmutual or malformed discovery without initializing" do
    start_finch()

    for {result, reason} <- [
          {%{"supportedVersions" => ["2025-06-18"], "capabilities" => %{}},
           :unsupported_protocol_version},
          {%{"supportedVersions" => ["2026-07-28", nil], "capabilities" => %{}},
           :invalid_discovery},
          {%{"supportedVersions" => ["2026-07-28"], "capabilities" => true}, :invalid_discovery}
        ] do
      peer =
        start_supervised!(
          {HTTPPeer,
           owner: self(), handler: &HTTPPeer.json(&1.json["id"], Modern.result(result))},
          id: make_ref()
        )

      assert {:error, ^reason} = connect(peer)

      assert [%{json: %{"method" => "server/discover"}}] = HTTPPeer.journal(peer)
    end

    unsupported =
      start_supervised!(
        {HTTPPeer,
         owner: self(),
         handler: fn request ->
           error = Server.error(request.json["id"], -32022, "Unsupported version")

           error =
             put_in(error, ["error", "data"], %{
               "requested" => @version,
               "supported" => ["2029-01-01"]
             })

           wire_error(400, error)
         end},
        id: :unsupported
      )

    assert {:error, :unsupported_protocol_version} = connect(unsupported)
    assert [%{json: %{"method" => "server/discover"}}] = HTTPPeer.journal(unsupported)
  end

  test "the modern client checks object results and confirms unsupported input rounds" do
    output = %{
      "type" => "object",
      "required" => ["amount"],
      "properties" => %{"amount" => %{"type" => "integer"}}
    }

    receipt = %{
      "name" => "receipt",
      "inputSchema" => %{"type" => "object"},
      "outputSchema" => output
    }

    peer =
      start_supervised!(
        {HTTPPeer,
         owner: self(),
         handler: fn %{json: %{"id" => id, "method" => method, "params" => params}} ->
           case {method, params["name"]} do
             {"server/discover", _} ->
               HTTPPeer.json(
                 id,
                 Modern.result(%{
                   "supportedVersions" => [@version],
                   "capabilities" => %{"tools" => %{}}
                 }),
                 [{"mcp-session-id", "ignore-me"}]
               )

             {"tools/list", _} ->
               tools =
                 for name <- ["ask", "stream", "missing", "structured", "uncertain"],
                     do: %{"name" => name, "inputSchema" => %{"type" => "object"}}

               invalid = %{
                 "name" => "invalid",
                 "inputSchema" => %{
                   "type" => "object",
                   "properties" => %{
                     "items" => %{
                       "type" => "array",
                       "items" => %{"type" => "integer", "x-mcp-header" => "Index"}
                     }
                   }
                 }
               }

               HTTPPeer.json(
                 id,
                 Modern.cacheable_result(%{"tools" => tools ++ [receipt, invalid]})
               )

             {"tools/call", "ask"} ->
               HTTPPeer.json(id, %{
                 "resultType" => "input_required",
                 "requestState" => "do-not-retry"
               })

             {"tools/call", "stream"} ->
               msg = Jason.encode!(%{"jsonrpc" => "2.0", "id" => "foreign", "method" => "ping"})
               {:stream, ["data: #{msg}\n\n"], :done}

             {"tools/call", "missing"} ->
               wire_error(404, Server.error(id, -32601, "Unavailable method"))

             {"tools/call", "structured"} ->
               HTTPPeer.json(
                 id,
                 Modern.result(%{"content" => [], "structuredContent" => [false, nil]})
               )

             {"tools/call", "receipt"} ->
               HTTPPeer.json(
                 id,
                 Modern.result(%{
                   "content" => [%{"type" => "text", "text" => "legacy receipt"}],
                   "structuredContent" => params["arguments"]
                 })
               )

             {"tools/call", "uncertain"} ->
               wire_error(
                 200,
                 Server.error(id, Modern.unconfirmed_effect_code(), "Outcome unconfirmed")
               )
           end
         end}
      )

    start_finch()
    assert {:ok, client} = connect(peer)
    assert {:ok, "legacy receipt"} = Client.call_tool(client, "receipt", %{"amount" => 42})

    assert {:ok,
            [ask, stream, missing, structured, uncertain, %Tool{result_schema: ^output} = tool]} =
             Client.tools(client)

    assert {:ok, "legacy receipt"} = Client.call_tool(client, "receipt", %{"amount" => "wrong"})
    assert {:error, :result_unconfirmed} = Client.call_tool(client, "uncertain", %{})
    assert {:tool_error, "The MCP peer requested unsupported input."} = ask.call.(%{})
    assert {:unknown, :unexpected_server_request} = stream.call.(%{})
    assert {:error, {:jsonrpc_error, -32601}} = missing.call.(%{})
    assert {:ok, "[false,null]"} = structured.call.(%{})
    assert {:unknown, :result_unconfirmed} = uncertain.call.(%{})
    assert {:ok, %{"amount" => 42}} = tool.call.(%{"amount" => 42})
    assert {:tool_error, _} = tool.call.(%{"amount" => "wrong"})
    assert :ok = Client.close(client)

    journal = HTTPPeer.journal(peer)

    assert Enum.map(journal, & &1.json["method"]) == [
             "server/discover",
             "tools/list",
             "tools/call",
             "tools/list",
             "tools/list",
             "tools/call",
             "tools/list" | List.duplicate("tools/call", 8)
           ]

    assert Enum.all?(journal, fn req ->
             req.headers["mcp-session-id"] == nil and
               req.headers["mcp-protocol-version"] == @version and
               req.headers["mcp-method"] == req.json["method"] and
               req.json["params"]["_meta"][@caps] == %{}
           end)
  end

  test "a named July call reads routing declarations with an invalid advertised output schema" do
    input = %{
      "type" => "object",
      "properties" => %{"order" => %{"type" => "string", "x-mcp-header" => "Order"}}
    }

    spec = %{
      "name" => "receipt",
      "inputSchema" => input,
      "outputSchema" => %{"type" => "object", "required" => "invalid-schema"}
    }

    handler = fn %{json: %{"id" => id, "method" => method}} ->
      result =
        case method do
          "server/discover" -> %{"supportedVersions" => [@version], "capabilities" => %{}}
          "tools/list" -> %{"tools" => [spec]}
          "tools/call" -> %{"content" => [%{"type" => "text", "text" => "received"}]}
        end

      HTTPPeer.json(id, Modern.result(result))
    end

    peer = start_supervised!({HTTPPeer, owner: self(), handler: handler})
    start_finch()
    assert {:ok, client} = connect(peer)
    assert {:error, :invalid_tools} = Client.tools(client)
    assert {:ok, "received"} = Client.call_tool(client, "receipt", %{"order" => "42"})
    assert List.last(HTTPPeer.journal(peer)).headers["mcp-param-order"] == "42"
    assert :ok = Client.close(client)
  end

  defp start_finch do
    start_supervised!({Finch, name: __MODULE__.Finch, pools: %{default: [protocols: [:http1]]}})
  end

  defp connect(peer) do
    Client.start_link(
      transport: :streamable_http,
      url: HTTPPeer.url(peer),
      finch: __MODULE__.Finch,
      protocol_version: @version
    )
  end

  defp plug_options(server) do
    Server.Plug.init(
      server: server,
      protocol_version: @version,
      authorize: fn conn ->
        case get_req_header(conn, "authorization") do
          [actor] when actor in ["Alice", "Bob"] -> {:ok, actor}
          _ -> {:error, :invalid_credentials}
        end
      end
    )
  end

  defp request(method, params \\ %{}),
    do: %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Modern.request_params(params)
    }

  defp routing(method, name \\ nil) do
    standard = [{"mcp-protocol-version", @version}, {"mcp-method", method}]
    if name, do: [{"mcp-name", name} | standard], else: standard
  end

  defp post(config, request, headers, actor \\ "Alice") do
    body = if is_binary(request), do: request, else: Jason.encode!(request)
    conn = Plug.Test.conn(:post, "/mcp", body)

    Server.Plug.call(
      %{conn | req_headers: headers ++ @media ++ [{"authorization", actor}]},
      config
    )
  end

  defp authorize(conn, actor), do: Plug.Conn.put_req_header(conn, "authorization", actor)

  defp encoded(value), do: "=?base64?#{Base.encode64(value)}?="

  defp wire_error(status, error),
    do: {status, [{"content-type", "application/json"}], Jason.encode!(error)}

  defp json(reply), do: {Jason.decode!(reply.resp_body), reply.status}
  defp text(%{"result" => %{"content" => [%{"text" => text}]}}), do: text

  defp assert_error(config, request, headers, status, code) do
    assert {%{"error" => %{"code" => ^code}}, ^status} =
             config |> post(request, headers) |> json()
  end
end
