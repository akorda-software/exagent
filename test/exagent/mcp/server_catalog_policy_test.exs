defmodule ExAgent.MCP.ServerCatalogPolicyTest do
  use ExUnit.Case, async: true

  import Plug.Conn, only: [get_req_header: 2, get_resp_header: 2]

  alias ExAgent.MCP.{Modern, Routing, Server}
  alias ExAgent.Tool

  @legacy "2025-06-18"
  @modern "2026-07-28"
  @groups [{"tools", "name"}, {"resources", "uri"}, {"prompts", "name"}]
  @alice ~w(hidden common next)
  @bob ~w(common next last)
  @names ~w(hidden common next last added)

  defp policy(%{principal: principal, kind: kind}, grants) do
    names = Agent.get(grants, &Map.fetch!(&1, principal))
    {:ok, Enum.map(names, &key(Atom.to_string(kind), &1))}
  end

  defp key("resources", name), do: "memo:" <> name
  defp key(_, name), do: name

  defp replicas do
    grants = start_supervised!({Agent, fn -> %{alice: @alice, bob: @bob} end})
    owner = self()

    tools =
      for name <- @names do
        properties =
          if name == "hidden",
            do: %{"order" => %{"type" => "string", "x-mcp-header" => "order"}},
            else: %{}

        Tool.new(
          name: name,
          parameters_json_schema: %{"type" => "object", "properties" => properties},
          call: fn ctx, args ->
            send(owner, {:effect, name, ctx.deps, args})
            name
          end
        )
      end

    opts = [
      tools: tools,
      resources: for(name <- @names, do: %{uri: key("resources", name), name: name, text: name}),
      prompts: for(name <- @names, do: %{name: name, messages: [%{role: "user", text: name}]}),
      page_size: 1,
      catalog_policy: &policy(&1, grants)
    ]

    first = start_supervised!({Server, opts}, id: :first)
    second = start_supervised!({Server, opts}, id: :second)
    {first, second, grants}
  end

  for version <- [@legacy, @modern] do
    @version version

    test "pages the authorized view and invalidates stale cursors under #{@version}" do
      {first, second, grants} = replicas()
      alice = endpoint(first, @version, "alice")
      bob = endpoint(first, @version, "bob")

      rotated =
        if @version == @modern,
          do: endpoint(second, @version, "bob-rotated"),
          else: %{bob | token: "bob-rotated"}

      cursors =
        for {kind, field} <- @groups, into: %{} do
          method = kind <> "/list"
          alice_first = key(kind, "hidden")
          bob_first = key(kind, "common")
          bob_next = key(kind, "next")

          assert {200, %{"result" => %{^kind => [%{^field => ^alice_first}]}}} =
                   rpc(alice, method)

          assert {200,
                  %{"result" => %{^kind => [%{^field => ^bob_first}], "nextCursor" => cursor}}} =
                   rpc(bob, method)

          assert {200, %{"result" => %{^kind => [%{^field => ^bob_next}]}}} =
                   rpc(rotated, method, %{"cursor" => cursor})

          {kind, cursor}
        end

      # Equal visible descriptors still do not transfer a cursor between principals.
      Agent.update(grants, &Map.put(&1, :alice, @bob))
      assert_invalid_cursor(alice, "tools/list", cursors["tools"])
      assert_invalid_cursor(rotated, "prompts/list", cursors["tools"])
      assert_invalid_cursor(rotated, "tools/list", "1")
      assert_invalid_cursor(rotated, "tools/list", cursors["tools"] <> "a")

      Agent.update(grants, &Map.put(&1, :bob, ["unknown" | Enum.reverse(@bob)] ++ ["next"]))

      assert {200, %{"result" => %{"tools" => [%{"name" => "next"}]}}} =
               rpc(rotated, "tools/list", %{"cursor" => cursors["tools"]})

      # This edit preserves the size and replaces an entry after the first page.
      Agent.update(grants, &Map.put(&1, :bob, ~w(common last added)))

      for {kind, field} <- @groups do
        method = kind <> "/list"
        bob_first = key(kind, "common")
        bob_next = key(kind, "last")
        assert_invalid_cursor(rotated, method, cursors[kind])

        assert {200, %{"result" => %{^kind => [%{^field => ^bob_first}], "nextCursor" => fresh}}} =
                 rpc(bob, method)

        assert {200, %{"result" => %{^kind => [%{^field => ^bob_next}]}}} =
                 rpc(rotated, method, %{"cursor" => fresh})
      end
    end

    test "conceals hidden targets before routing, resolution and execution under #{@version}" do
      {first, second, grants} = replicas()
      alice = endpoint(first, @version, "alice")
      bob = endpoint(second, @version, "bob")
      status = if @version == @modern, do: 400, else: 200
      resource_code = if @version == @modern, do: -32602, else: -32002
      args = %{"order" => "42", "principal" => "alice"}

      for {method, field, hidden, missing, code, args} <- [
            {"tools/call", "name", "hidden", "missing", -32602, %{"arguments" => args}},
            {"resources/read", "uri", "memo:hidden", "memo:missing", resource_code, %{}},
            {"prompts/get", "name", "hidden", "missing", -32602, %{}}
          ] do
        assert {^status, %{"error" => %{"code" => ^code} = error}} =
                 rpc(bob, method, Map.put(args, field, missing))

        assert {^status, %{"error" => ^error}} = rpc(bob, method, Map.put(args, field, hidden))
      end

      if @version == @modern do
        headers = [{"mcp-param-order", "42"}]
        hidden = %{"name" => "hidden", "arguments" => args}
        missing = %{hidden | "name" => "missing"}

        assert {400, %{"error" => %{"code" => -32602}}} =
                 denied =
                 rpc(bob, "tools/call", hidden, headers)

        assert rpc(bob, "tools/call", missing, headers) == denied
        assert rpc(bob, "tools/call", hidden) == denied
        assert {400, %{"error" => %{"code" => -32020}}} = rpc(alice, "tools/call", hidden)
      end

      refute_received {:effect, _, _, _}

      assert {200, %{"result" => %{"contents" => [_]}}} =
               rpc(alice, "resources/read", %{"uri" => "memo:hidden"})

      assert {200, %{"result" => %{"messages" => [_]}}} =
               rpc(alice, "prompts/get", %{"name" => "hidden"})

      headers = if @version == @modern, do: [{"mcp-param-order", "42"}], else: []

      assert {200, %{"result" => %{"isError" => false}}} =
               rpc(alice, "tools/call", %{"name" => "hidden", "arguments" => args}, headers)

      assert_received {:effect, "hidden", :alice, ^args}

      Agent.update(grants, &Map.put(&1, :bob, ["common"]))

      assert {^status, %{"error" => %{"code" => -32602}}} =
               rpc(bob, "tools/call", %{"name" => "next"})

      refute_received {:effect, _, _, _}
    end
  end

  test "a policy deadline kills its worker and keeps session control responsive" do
    timeout = 1_000
    server = controlled_server(catalog_policy_timeout: timeout, max_calls: 1)
    alice = endpoint(server, @legacy, "alice")
    bob = endpoint(server, @legacy, "bob")
    before = System.monotonic_time(:millisecond)

    call = Task.async(fn -> rpc(alice, "tools/call", %{"name" => "echo"}) end)
    assert_receive {:policy, :alice, :tools, deadline, worker}, 2_000
    monitor = Process.monitor(worker)
    assert deadline >= before + timeout
    assert deadline <= System.monotonic_time(:millisecond) + timeout
    assert {200, %{"result" => %{}}} = rpc(alice, "ping", %{}, [], 8)
    assert {200, %{"error" => %{"code" => -32000}}} = rpc(bob, "tools/list")
    refute_received {:policy, :bob, _, _, _}

    assert {200, %{"id" => 7, "error" => %{"code" => -32603}}} = Task.await(call, 2_000)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    assert %{catalog_checks: checks, pending: pending} = :sys.get_state(server)
    assert checks == %{} and pending == %{}
    refute_received :effect

    call = Task.async(fn -> rpc(alice, "tools/call", %{"name" => "echo"}) end)
    assert_receive {:policy, :alice, :tools, _, worker}
    send(worker, :allow)
    assert {200, %{"result" => %{"isError" => false}}} = Task.await(call)
    assert_received :effect
  end

  test "legacy cancellation and deletion retire outstanding policy checks" do
    server = controlled_server(catalog_policy_timeout: 5_000)
    alice = endpoint(server, @legacy, "alice")
    pending = fn -> post(alice, "tools/call", %{"name" => "echo"}) end
    call = Task.async(pending)
    assert_receive {:policy, :alice, :tools, _, worker}
    monitor = Process.monitor(worker)

    assert {200, %{"error" => %{"code" => -32600, "message" => "Request ID in use"}}} =
             rpc(alice, "tools/list")

    params = %{"requestId" => 7}
    assert post(%{alice | token: "bob"}, "notifications/cancelled", params, [], nil).status == 404
    assert Process.alive?(worker)
    assert post(alice, "notifications/cancelled", params, [], nil).status == 202
    assert Task.await(call).status == 202
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

    call = Task.async(pending)
    assert_receive {:policy, :alice, :tools, _, worker}
    monitor = Process.monitor(worker)
    conn = Plug.Test.conn("DELETE", "/mcp")
    conn = %{conn | req_headers: [{"authorization", alice.token}, {"mcp-session-id", alice.sid}]}
    assert Server.Plug.call(conn, alice.plug).status == 204
    assert Task.await(call).status == 202
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    assert %{catalog_checks: %{}, pending: %{}} = :sys.get_state(server)
    refute_received :effect
  end

  test "catalogue policy failures reject without diagnostic details or partial grants" do
    owner = self()
    callback = start_supervised!({Agent, fn -> fn -> {:ok, []} end end})

    server =
      start_supervised!(
        {Server,
         tools: [effect_tool(owner)], catalog_policy: fn _ -> Agent.get(callback, & &1).() end}
      )

    bob = endpoint(server, @modern, "bob")

    for failure <- [
          fn -> {:ok, ["echo", :invalid]} end,
          fn -> {:error, "policy diagnostic"} end,
          fn -> raise "policy diagnostic" end,
          fn -> throw("policy diagnostic") end,
          fn -> Process.exit(self(), :kill) end
        ] do
      Agent.update(callback, fn _ -> failure end)

      for name <- ["echo", "missing"] do
        assert {200,
                %{
                  "id" => 7,
                  "error" =>
                    %{"code" => -32603, "message" => "Catalogue authorization unavailable"} =
                      error
                }} =
                 rpc(bob, "tools/call", %{"name" => name})

        assert map_size(error) == 2
      end
    end

    assert Process.alive?(server)
    refute_received :effect
  end

  test "policy endpoints advertise empty catalogues independently of hidden entries" do
    server = start_supervised!({Server, tools: [], catalog_policy: fn _ -> {:ok, []} end})
    bob = endpoint(server, @modern, "bob")

    assert {200, %{"result" => %{"capabilities" => caps}}} = rpc(bob, "server/discover")
    assert caps == %{"tools" => %{}, "resources" => %{}, "prompts" => %{}}

    for {method, key} <- [
          {"tools/list", "tools"},
          {"resources/list", "resources"},
          {"resources/templates/list", "resourceTemplates"},
          {"prompts/list", "prompts"}
        ] do
      response = post(bob, method, %{})
      assert get_resp_header(response, "cache-control") == ["no-store"]
      assert %{"result" => %{^key => []} = result} = Jason.decode!(response.resp_body)
      refute Map.has_key?(result, "nextCursor")
    end
  end

  test "catalogue policy options validate at start" do
    assert_raise ArgumentError, ~r/:catalog_policy/, fn ->
      Server.start_link(tools: [], catalog_policy: fn _, _ -> {:ok, []} end)
    end

    assert_raise ArgumentError, ~r/:catalog_policy_timeout/, fn ->
      Server.start_link(tools: [], catalog_policy_timeout: 0)
    end
  end

  defp controlled_server(opts) do
    owner = self()

    policy = fn %{principal: principal, kind: kind, deadline: deadline} ->
      send(owner, {:policy, principal, kind, deadline, self()})
      receive do: (:allow -> {:ok, ["echo"]})
    end

    start_supervised!({Server, [tools: [effect_tool(owner)], catalog_policy: policy] ++ opts})
  end

  defp effect_tool(owner) do
    Tool.new(
      name: "echo",
      call: fn _, _ ->
        send(owner, :effect)
        "ok"
      end
    )
  end

  defp assert_invalid_cursor(endpoint, method, cursor) do
    status = if endpoint.version == @modern, do: 400, else: 200

    assert {^status, %{"error" => %{"code" => -32602, "message" => "Invalid cursor"}}} =
             rpc(endpoint, method, %{"cursor" => cursor})
  end

  defp endpoint(server, version, token) do
    plug =
      Server.Plug.init(
        server: server,
        protocol_version: version,
        authorize: fn conn ->
          case get_req_header(conn, "authorization") do
            ["alice"] -> {:ok, :alice}
            [token] when token in ["bob", "bob-rotated"] -> {:ok, :bob}
            _ -> {:error, :invalid_credentials}
          end
        end
      )

    endpoint = %{plug: plug, version: version, token: token, sid: nil}

    if version == @legacy do
      conn =
        post(endpoint, "initialize", %{
          "protocolVersion" => @legacy,
          "capabilities" => %{},
          "clientInfo" => %{"name" => "test", "version" => "1"}
        })

      assert conn.status == 200
      [sid] = get_resp_header(conn, "mcp-session-id")
      endpoint = %{endpoint | sid: sid}
      assert post(endpoint, "notifications/initialized", %{}, [], nil).status == 202
      endpoint
    else
      endpoint
    end
  end

  defp rpc(endpoint, method, params \\ %{}, headers \\ [], id \\ 7) do
    conn = post(endpoint, method, params, headers, id)
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp post(endpoint, method, params, headers \\ [], id \\ 7) do
    {params, headers} =
      if endpoint.version == @modern do
        {:ok, routing} = Routing.outgoing(method, params, @modern, %{})
        {Modern.request_params(params), headers ++ routing}
      else
        {params, headers}
      end

    headers =
      [
        {"authorization", endpoint.token},
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"}
        | headers
      ]

    headers = if endpoint.sid, do: [{"mcp-session-id", endpoint.sid} | headers], else: headers
    request = %{"jsonrpc" => "2.0", "method" => method, "params" => params}
    request = if id, do: Map.put(request, "id", id), else: request
    conn = Plug.Test.conn("POST", "/mcp", Jason.encode!(request))
    Server.Plug.call(%{conn | req_headers: headers}, endpoint.plug)
  end
end
