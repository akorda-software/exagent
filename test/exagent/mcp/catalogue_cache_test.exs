defmodule ExAgent.MCP.CatalogueCacheTest do
  use ExUnit.Case, async: true

  alias ExAgent.MCP.{Client, Modern}
  alias ExAgent.Test.MCPHTTPServer, as: Peer

  @principal %{"id" => "reader", "version" => "1"}
  @args %{"text" => "value"}
  @ttl %{"ttlMs" => 60_000, "cacheScope" => "private"}
  @notification %{"jsonrpc" => "2.0", "method" => "notifications/tools/list_changed"}
  @pool __MODULE__.Pool

  setup do
    start_supervised!({Finch, name: @pool, pools: %{default: [protocols: [:http1], size: 4]}})
    :ok
  end

  test "a named HTTP call reuses all three pages and still sends every tool call" do
    {peer, client} = open_http()

    for _ <- 1..2, do: assert(Client.call_tool(client, "echo", @args) == {:ok, "value"})

    assert cursors(peer) == [nil, "p2", "p3"]
    assert [%{"mcp-param-echo" => "value"}, %{"mcp-param-echo" => "value"}] = calls(peer)
  end

  test "20 simultaneous cold direct calls share one full traversal" do
    {peer, client} = open_http()

    results =
      1..20
      |> Task.async_stream(fn _ -> Client.call_tool(client, "echo", @args) end,
        max_concurrency: 20
      )
      |> Enum.to_list()

    assert results == List.duplicate({:ok, {:ok, "value"}}, 20)
    assert cursors(peer) == [nil, "p2", "p3"]

    assert Enum.map(calls(peer), &Map.take(&1, ["mcp-param-echo"])) ==
             List.duplicate(%{"mcp-param-echo" => "value"}, 20)
  end

  test "another credential can fill the cache while the previous cold read is in flight" do
    credentials = start_supervised!({Agent, fn -> {@principal, "alpha"} end})

    list = fn id, %{headers: %{"authorization" => "Bearer " <> token}} ->
      if token == "alpha", do: :hold, else: complete(id, single_page(token))
    end

    {peer, client} = open_http(auth: [headers_provider: provider(credentials)], list: list)
    alpha = Task.async(fn -> Client.tools(client) end)

    assert_receive {:mcp_request, ^peer, worker,
                    %{json: %{"method" => "tools/list", "id" => id}}},
                   2_000

    Agent.update(credentials, fn _ -> {@principal, "beta"} end)
    assert {:ok, [%{description: "beta"}]} = Client.tools(client)
    Peer.release(worker, complete(id, single_page("alpha")))
    assert {:ok, [%{description: "alpha"}]} = Task.await(alpha)
    assert {:ok, [%{description: "beta"}]} = Client.tools(client)
    assert cursors(peer) == [nil, nil]
  end

  test "a waiter can discover after the cold leader dies" do
    sequence = :atomics.new(1, [])

    list = fn id, _ ->
      if :atomics.add_get(sequence, 1, 1) == 1,
        do: :hold,
        else: complete(id, single_page("recovered"))
    end

    {peer, client} = open_http(list: list)
    leader = spawn(fn -> Client.tools(client) end)
    assert_receive {:mcp_request, ^peer, _, %{json: %{"method" => "tools/list"}}}, 2_000
    waiter = Task.async(fn -> Client.tools(client) end)
    await_waiter(client, waiter.pid)
    Process.exit(leader, :kill)

    assert {:ok, [%{description: "recovered"}]} = Task.await(waiter)
    assert {:ok, [%{description: "recovered"}]} = Client.tools(client)
    assert cursors(peer) == [nil, nil]
    assert %{catalogue_flight: nil, pending: %{}} = :sys.get_state(client)
  end

  test "the earliest page expiry refreshes from the first page" do
    hints = fn
      "p2" -> %{@ttl | "ttlMs" => 10}
      _ -> @ttl
    end

    {peer, client} = open_http(list: &pages(&1, &2, hints))
    assert {:ok, "value"} = Client.call_tool(client, "echo", @args)
    Process.sleep(30)
    assert {:ok, "value"} = Client.call_tool(client, "echo", @args)
    assert cursors(peer) == [nil, "p2", "p3", nil, "p2", "p3"]
  end

  test "missing or unusable hints leave discovery on the wire" do
    for hint <- [
          %{},
          %{@ttl | "ttlMs" => 0},
          %{@ttl | "ttlMs" => -1},
          %{@ttl | "ttlMs" => 1.5},
          %{@ttl | "cacheScope" => "unknown"},
          Map.delete(@ttl, "cacheScope")
        ] do
      {peer, client} = open_http(list: &pages(&1, &2, fn _ -> hint end))
      assert {:ok, "value"} = Client.call_tool(client, "echo", @args)
      assert {:ok, "value"} = Client.call_tool(client, "echo", @args)
      assert cursors(peer) == [nil, "p2", "p3", nil, "p2", "p3"]
    end
  end

  test "any non-cacheable page or inconsistent scope prevents reuse of the catalogue" do
    for last <- [%{@ttl | "ttlMs" => 0}, %{@ttl | "cacheScope" => "public"}] do
      hints = fn
        "p3" -> last
        _ -> @ttl
      end

      {peer, client} = open_http(list: &pages(&1, &2, hints))
      for _ <- 1..2, do: assert(Client.call_tool(client, "echo", @args) == {:ok, "value"})
      assert cursors(peer) == [nil, "p2", "p3", nil, "p2", "p3"]
    end
  end

  test "each client keeps a separate cache even for a public catalogue" do
    {peer, first} =
      open_http(list: &pages(&1, &2, fn _ -> %{@ttl | "cacheScope" => "public"} end))

    second = start_client(peer, static_headers())

    for client <- [first, first, second, second] do
      assert {:ok, "value"} = Client.call_tool(client, "echo", @args)
    end

    assert cursors(peer) == [nil, "p2", "p3", nil, "p2", "p3"]
  end

  test "a provider keeps cache hits inside the exact principal and credential" do
    credentials = start_supervised!({Agent, fn -> {@principal, "alpha"} end})

    {peer, client} =
      open_http(auth: [headers_provider: provider(credentials)], list: &auth_pages/2)

    for _ <- 1..2, do: assert(Client.call_tool(client, "echo", @args) == {:ok, "value"})
    assert cursors(peer) == [nil, "p2", "p3"]

    for {principal, token, n} <- [
          {@principal, "beta", 6},
          {@principal, "alpha", 9},
          {%{@principal | "id" => "other"}, "alpha", 12}
        ] do
      Agent.update(credentials, fn _ -> {principal, token} end)
      assert {:ok, "value"} = Client.call_tool(client, "echo", @args)
      assert length(cursors(peer)) == n
    end

    assert Enum.map(calls(peer), &Map.take(&1, ~w(mcp-param-alpha mcp-param-beta))) ==
             [
               %{"mcp-param-alpha" => "value"},
               %{"mcp-param-alpha" => "value"},
               %{"mcp-param-beta" => "value"},
               %{"mcp-param-alpha" => "value"},
               %{"mcp-param-alpha" => "value"}
             ]
  end

  test "a rotation between the cache lookup and upload refreshes routing before the tool call" do
    credentials = start_supervised!({Agent, fn -> {"alpha", false} end})

    current = fn _ ->
      token =
        Agent.get_and_update(credentials, fn
          {token, true} -> {token, {"beta", false}}
          {token, false} = state -> {token, state}
        end)

      {:ok, @principal, [{"authorization", "Bearer " <> token}]}
    end

    {peer, client} = open_http(auth: [headers_provider: current], list: &auth_pages/2)
    assert {:ok, "value"} = Client.call_tool(client, "echo", @args)

    Agent.update(credentials, fn _ -> {"alpha", true} end)
    assert {:ok, "value"} = Client.call_tool(client, "echo", @args)

    assert cursors(peer) == [nil, "p2", "p3", nil, "p2", "p3"]

    assert [
             %{"authorization" => "Bearer alpha", "mcp-param-alpha" => "value"},
             %{"authorization" => "Bearer beta", "mcp-param-beta" => "value"} = rotated
           ] = calls(peer)

    refute Map.has_key?(rotated, "mcp-param-alpha")
  end

  test "confirmed unknown tool and SSE catalogue change invalidate without replay" do
    event = start_supervised!({Agent, fn -> :ordinary end})

    respond = fn id, request ->
      case Agent.get(event, & &1) do
        :ordinary ->
          tool_result(id, request)

        :unknown ->
          {400, [{"content-type", "application/json"}],
           wire(%{"id" => id, "error" => %{"code" => -32602, "message" => "Unknown tool: echo"}})}

        :unconfirmed ->
          {200, [{"content-type", "application/json"}],
           wire(%{"id" => id, "error" => %{"code" => 10_001, "message" => "pending"}})}

        :changed ->
          {:stream, [sse(@notification), sse(%{"id" => id, "result" => success("value")})], :end}
      end
    end

    {peer, client} = open_http(call: respond)
    assert {:ok, "value"} = Client.call_tool(client, "echo", @args)

    Agent.update(event, fn _ -> :unconfirmed end)
    assert {:error, :result_unconfirmed} = Client.call_tool(client, "echo", @args)
    assert length(cursors(peer)) == 3
    assert length(calls(peer)) == 2

    Agent.update(event, fn _ -> :unknown end)
    assert {:error, {:jsonrpc_error, -32602}} = Client.call_tool(client, "echo", @args)
    assert length(cursors(peer)) == 3
    assert length(calls(peer)) == 3

    Agent.update(event, fn _ -> :changed end)
    assert {:ok, "value"} = Client.call_tool(client, "echo", @args)
    assert length(cursors(peer)) == 6
    assert length(calls(peer)) == 4

    Agent.update(event, fn _ -> :ordinary end)
    assert {:ok, "value"} = Client.call_tool(client, "echo", @args)
    assert length(cursors(peer)) == 9
    assert length(calls(peer)) == 5
  end

  test "a list reply received after an SSE invalidation cannot repopulate the cache" do
    first = :atomics.new(1, [])

    list = fn id, _ ->
      result = Map.put(@ttl, "tools", [spec("echo")])

      if :atomics.add_get(first, 1, 1) == 1 do
        {:stream, [sse(@notification), sse(%{"id" => id, "result" => Modern.result(result)})],
         :end}
      else
        complete(id, result)
      end
    end

    {peer, client} = open_http(list: list)

    for _ <- 1..3, do: assert({:ok, [%{name: "echo"}]} = Client.tools(client))
    assert cursors(peer) == [nil, nil]
  end

  test "an expired HTTP session cannot supply cached declarations after reconnect" do
    sessions = :atomics.new(1, [])

    handler = fn
      %{json: %{"method" => "initialize", "id" => id}} ->
        Peer.initialize(id, "session-#{:atomics.add_get(sessions, 1, 1)}")

      %{json: %{"method" => "tools/list", "id" => id}, headers: headers} ->
        description = headers["mcp-session-id"]
        Peer.json(id, Map.put(@ttl, "tools", [%{spec("echo") | "description" => description}]))

      %{json: %{"method" => "tools/call"}} ->
        {404, [], ""}

      request ->
        Peer.normal(request)
    end

    peer = start_supervised!({Peer, owner: self(), handler: handler})

    client =
      start_supervised!(
        {Client,
         transport: :streamable_http,
         protocol_version: "2025-06-18",
         url: Peer.url(peer),
         finch: @pool}
      )

    for _ <- 1..2, do: assert({:ok, [%{description: "session-1"}]} = Client.tools(client))
    assert {:error, :session_expired} = Client.call_tool(client, "echo", @args)
    assert :ok = Client.reconnect(client)
    for _ <- 1..2, do: assert({:ok, [%{description: "session-2"}]} = Client.tools(client))
    assert cursors(peer) == [nil, nil]
  end

  test "over-budget catalogues are still usable and are reread on the next call" do
    for tools <- [
          for(n <- 1..257, do: spec("tool_#{n}")),
          [%{spec("extra") | "description" => String.duplicate("x", 1_048_576)}]
        ] do
      list = fn id, _ -> complete(id, Map.put(@ttl, "tools", [spec("echo") | tools])) end

      {peer, client} =
        open_http(list: list, options: [max_tools: 300, max_response_bytes: 2_097_152])

      for _ <- 1..2, do: assert(Client.call_tool(client, "echo", @args) == {:ok, "value"})
      assert cursors(peer) == [nil, nil]
    end
  end

  @tag :mcp_e2e
  test "a stdio subprocess keeps its cache until a real notification or confirmed rejection" do
    client =
      start_supervised!(
        {Client, command: System.find_executable("python3"), args: ["-u", "-c", stdio_peer()]}
      )

    assert {:ok, [%{description: "list 1"}]} = Client.tools(client)
    assert {:ok, [%{description: "list 1"}]} = Client.tools(client)
    assert {:ok, "changed"} = Client.call_tool(client, "echo", %{"text" => "change"})
    assert {:ok, [%{description: "list 2"}]} = Client.tools(client)
    assert {:ok, [%{description: "list 2"}]} = Client.tools(client)
    assert {:error, {:jsonrpc_error, -32602}} = Client.call_tool(client, "echo", %{})
    assert {:ok, [%{description: "list 3"}]} = Client.tools(client)
  end

  defp open_http(opts \\ []) do
    list = Keyword.get(opts, :list, &pages/2)
    call = Keyword.get(opts, :call, &tool_result/2)

    handler = fn %{json: %{"method" => method, "id" => id}} = request ->
      case method do
        "server/discover" ->
          complete(id, %{"supportedVersions" => [Modern.version()], "capabilities" => %{}})

        "tools/list" ->
          list.(id, request)

        "tools/call" ->
          call.(id, request)
      end
    end

    peer =
      start_supervised!({Peer, owner: self(), handler: handler}, id: make_ref())

    auth = Keyword.get_lazy(opts, :auth, &static_headers/0)
    {peer, start_client(peer, auth ++ Keyword.get(opts, :options, []))}
  end

  defp static_headers, do: [finch: @pool]

  defp start_client(peer, opts) do
    base = [transport: :streamable_http, url: Peer.url(peer), protocol_version: Modern.version()]
    start_supervised!({Client, base ++ opts}, id: make_ref())
  end

  defp provider(credentials) do
    fn _ ->
      {principal, token} = Agent.get(credentials, & &1)
      {:ok, principal, [{"authorization", "Bearer " <> token}]}
    end
  end

  defp pages(id, request, hints \\ fn _ -> @ttl end, suffix \\ "Echo") do
    cursor = request.json["params"]["cursor"]

    page =
      case cursor do
        nil -> %{"tools" => [spec("echo", suffix)], "nextCursor" => "p2"}
        "p2" -> %{"tools" => [spec("middle")], "nextCursor" => "p3"}
        "p3" -> %{"tools" => [spec("last")]}
      end

    complete(id, Map.merge(page, hints.(cursor)))
  end

  defp auth_pages(id, %{headers: %{"authorization" => "Bearer " <> token}} = request),
    do: pages(id, request, fn _ -> @ttl end, token)

  defp single_page(description),
    do: Map.put(@ttl, "tools", [%{spec("echo") | "description" => description}])

  defp await_waiter(client, pid, attempts \\ 200)
  defp await_waiter(_client, _pid, 0), do: flunk("cold lookup did not join the active traversal")

  defp await_waiter(client, pid, attempts) do
    unless Enum.any?(:sys.get_state(client).pending, fn {_, request} ->
             elem(request.from, 0) == pid and Map.has_key?(request, :catalogue_waiter)
           end) do
      Process.sleep(5)
      await_waiter(client, pid, attempts - 1)
    end
  end

  defp spec(name, suffix \\ "Echo") do
    %{
      "name" => name,
      "description" => name,
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"text" => %{"type" => "string", "x-mcp-header" => suffix}}
      }
    }
  end

  defp complete(id, result), do: Peer.json(id, Modern.result(result))
  defp success(text), do: Modern.result(%{"content" => [%{"type" => "text", "text" => text}]})

  defp tool_result(id, request),
    do: Peer.json(id, success(request.json["params"]["arguments"]["text"]))

  defp cursors(peer) do
    for %{json: %{"method" => "tools/list", "params" => params}} <- Peer.journal(peer),
        do: params["cursor"]
  end

  defp calls(peer) do
    for %{json: %{"method" => "tools/call"}, headers: headers} <- Peer.journal(peer), do: headers
  end

  defp wire(message), do: Jason.encode!(Map.put(message, "jsonrpc", "2.0"))
  defp sse(message), do: "data: " <> wire(message) <> "\n\n"

  defp stdio_peer do
    """
    import json, sys

    count = 0
    def send(body):
        print(json.dumps(dict({"jsonrpc": "2.0"}, **body)), flush=True)

    for line in sys.stdin:
        req = json.loads(line)
        method = req["method"]
        if method == "initialize":
            result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {"listChanged": True}},
                      "serverInfo": {"name": "fixture", "version": "1"}}
        elif method == "tools/list":
            count += 1
            result = {"tools": [{"name": "echo", "description": f"list {count}"}],
                      "ttlMs": 60000, "cacheScope": "private"}
        elif method == "tools/call":
            if req["params"]["arguments"].get("text") == "change":
                send({"method": "notifications/tools/list_changed"})
                result = {"content": [{"type": "text", "text": "changed"}]}
            else:
                send({"id": req["id"], "error": {"code": -32602, "message": "Unknown tool: echo"}})
                continue
        else:
            continue
        send({"id": req["id"], "result": result})
    """
  end
end
