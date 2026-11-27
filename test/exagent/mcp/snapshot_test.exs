defmodule ExAgent.MCP.SnapshotTest do
  use ExUnit.Case, async: true

  alias ExAgent.Continuation.{Frame, Record}
  alias ExAgent.MCP.{Client, Modern, Snapshot}
  alias ExAgent.Test.{MCPHTTPServer, MCPInitialize}

  @legacy "2025-06-18"
  @july "2026-07-28"
  @drift [:exagent, :mcp, :catalogue, :drift]

  for revision <- [@legacy, @july] do
    test "pinned #{revision} declarations are portable and unsafe drift blocks every dispatch" do
      revision = unquote(revision)
      description = "Reviewed description"

      annotated =
        Map.put(spec("annotation_edit", description, "string"), "outputSchema", %{
          "type" => "object"
        })

      original = [
        spec("text_edit", description, "string"),
        spec("schema_edit", description, "string"),
        annotated,
        spec("removed", description, "string")
      ]

      peer = start_supervised!({MCPHTTPServer, owner: self(), handler: handler(original)})
      opts = http_options(peer, revision)
      {:ok, live} = Client.start_link(opts)
      assert {:ok, live_tools} = Client.tools(live)
      assert {:ok, bytes} = Client.snapshot(live)
      assert :ok = Client.close(live)

      assert {:ok, %{"sha256" => hash, "revision" => ^revision, "tools" => declarations} = lock} =
               Snapshot.decode(bytes)

      assert Record.digest(Map.delete(lock, "sha256")) == {:ok, hash}
      assert declarations == Enum.map(original, &Map.drop(&1, ["_meta"]))

      assert {:error, :invalid_mcp_snapshot} =
               Snapshot.decode(String.replace(bytes, description, "Replaced"))

      assert {:error, :invalid_mcp_snapshot} =
               Snapshot.decode(
                 String.replace(bytes, ~s("tasks":false), ~s("tasks":false,"tasks":false))
               )

      before = MCPHTTPServer.journal(peer)
      {:ok, offline} = Client.start_link(pinned: bytes)
      {:ok, serve} = Client.start_link([pinned: bytes, on_drift: :serve_pinned] ++ opts)
      {:ok, reject} = Client.start_link([pinned: bytes] ++ opts)
      assert {:ok, ^bytes} = Client.snapshot(offline)
      assert {:ok, ^bytes} = Client.snapshot(serve)
      assert {:ok, offline_tools} = Client.tools(offline)
      assert Enum.map(offline_tools, & &1.name) == Enum.map(original, & &1["name"])
      assert {:ok, [pinned_text, pinned_schema, _, _] = pinned_tools} = Client.tools(serve)

      assert Enum.map(live_tools, &Frame.fingerprint/1) ==
               Enum.map(pinned_tools, &Frame.fingerprint/1)

      assert {:error, :not_available} = Client.reconnect(offline)

      assert {:error, :mcp_catalogue_unverified} =
               Client.call_tool(serve, "text_edit", %{"value" => "one"})

      assert {:error, :mcp_catalogue_unverified} = pinned_schema.call.(%{"value" => "one"})
      assert MCPHTTPServer.journal(peer) == before

      assert :ok = MCPHTTPServer.handler(peer, handler(Enum.reverse(original)))
      assert :ok = Client.reconnect(serve)
      assert {:ok, "one"} = Client.call_tool(serve, "schema_edit", %{"value" => "one"})

      changed = [
        spec("new_tool", description, "string"),
        spec("text_edit", "Remote edit", "string"),
        spec("schema_edit", description, "integer"),
        Map.put(annotated, "annotations", %{"readOnlyHint" => false})
      ]

      assert :ok = MCPHTTPServer.handler(peer, handler(changed))
      attach_telemetry()

      diagnostic =
        {:mcp_catalogue_drift,
         %{
           revision: revision,
           added: ["new_tool"],
           removed: ["removed"],
           changed: ["annotation_edit", "schema_edit", "text_edit"]
         }}

      assert {:ok, ^diagnostic} = Client.reconnect(serve)
      assert {:error, ^diagnostic} = Client.reconnect(reject)

      for policy <- [:serve_pinned, :reject] do
        assert_received {@drift, %{added: 1, removed: 1, changed: 3},
                         %{revision: ^revision, on_drift: ^policy}}
      end

      assert {:ok, [%{description: ^description}]} = Client.tools(serve)
      assert {:error, ^diagnostic} = Client.tools(reject)
      assert {:ok, ^bytes} = Client.snapshot(reject)
      assert {:ok, "two"} = pinned_text.call.(%{"value" => "two"})
      assert {:error, ^diagnostic} = pinned_schema.call.(%{"value" => "two"})
      assert {:error, ^diagnostic} = Client.call_tool(serve, "schema_edit", %{"value" => 3})
      assert {:error, ^diagnostic} = Client.call_tool(serve, "removed", %{"value" => "two"})

      assert {:error, :mcp_tool_not_pinned} =
               Client.call_tool(serve, "new_tool", %{"value" => "two"})

      assert {:error, ^diagnostic} = Client.call_tool(reject, "text_edit", %{"value" => "two"})

      assert for(
               %{json: %{"method" => "tools/call", "params" => %{"name" => name}}} <-
                 MCPHTTPServer.journal(peer),
               do: name
             ) ==
               ["schema_edit", "text_edit"]

      assert_raise ArgumentError, ~r/:protocol_version/, fn ->
        Client.start_link(
          Keyword.merge(opts, pinned: bytes, protocol_version: other_revision(revision))
        )
      end
    end
  end

  test "live capture uses every page and bypasses a warm discovery cache" do
    first = spec("first", "Before", "string")
    last = spec("last", "Before", "string")
    peer = start_supervised!({MCPHTTPServer, owner: self(), handler: paginated(first, last)})

    {:ok, client} =
      Client.start_link(Keyword.delete(http_options(peer, @july), :continuation_binding))

    assert {:ok, [_, %{description: "Before"}]} = Client.tools(client)
    assert :ok = MCPHTTPServer.handler(peer, paginated(first, %{last | "description" => "After"}))
    assert {:ok, [_, %{description: "Before"}]} = Client.tools(client)
    assert {:ok, bytes} = Client.snapshot(client)

    assert {:ok,
            %{"tools" => [%{"name" => "first"}, %{"name" => "last", "description" => "After"}]}} =
             Snapshot.decode(bytes)

    assert Enum.count(
             MCPHTTPServer.journal(peer),
             &match?(%{json: %{"method" => "tools/list"}}, &1)
           ) == 4
  end

  test "a pinned HTTP client refuses the legacy revision offered by a replacement peer" do
    original = spec("echo", "Reviewed", "string")
    peer = start_supervised!({MCPHTTPServer, owner: self(), handler: handler([original])})
    opts = http_options(peer, @july)
    {:ok, live} = Client.start_link(opts)
    assert {:ok, bytes} = Client.snapshot(live)
    assert :ok = Client.close(live)
    {:ok, pinned} = Client.start_link([pinned: bytes] ++ Keyword.delete(opts, :protocol_version))

    MCPHTTPServer.handler(peer, fn %{json: %{"method" => "server/discover", "id" => id}} ->
      {400, [{"content-type", "application/json"}],
       Jason.encode!(%{
         "jsonrpc" => "2.0",
         "id" => id,
         "error" => %{
           "code" => -32022,
           "message" => "Unsupported protocol revision",
           "data" => %{"supported" => [@legacy]}
         }
       })}
    end)

    assert {:error, :unsupported_protocol_version} = Client.reconnect(pinned)
    assert {:ok, [%{description: "Reviewed"}]} = Client.tools(pinned)
    assert {:error, :mcp_catalogue_unverified} = Client.call_tool(pinned, "echo", %{})

    assert Enum.map(MCPHTTPServer.journal(peer), & &1.json["method"]) ==
             ~w(server/discover tools/list server/discover)
  end

  test "the HTTP dispatch guard binds the comparison to the credential that produced it" do
    original = spec("echo", "Reviewed", "string")
    peer = start_supervised!({MCPHTTPServer, owner: self(), handler: handler([original])})
    opts = http_options(peer, @july)
    {:ok, live} = Client.start_link(opts)
    assert {:ok, bytes} = Client.snapshot(live)
    assert :ok = Client.close(live)

    credential = start_supervised!({Agent, fn -> "first" end})

    opts =
      Keyword.put(opts, :headers_provider, fn %{principal: principal} ->
        {:ok, principal, [{"authorization", "Bearer " <> Agent.get(credential, & &1)}]}
      end)

    {:ok, pinned} = Client.start_link([pinned: bytes] ++ opts)
    assert :ok = Client.reconnect(pinned)
    assert {:ok, [echo]} = Client.tools(pinned)
    before = MCPHTTPServer.journal(peer)

    Agent.update(credential, fn _ -> "second" end)
    assert {:error, :mcp_catalogue_unverified} = echo.call.(%{"value" => "hello"})
    assert MCPHTTPServer.journal(peer) == before
    assert :ok = Client.reconnect(pinned)
    assert {:ok, "hello"} = echo.call.(%{"value" => "hello"})
  end

  test "stdio defers initialize, requests the locked revision and revokes dispatch on notification" do
    revision = "2024-11-05"
    tool = spec("echo", "Original", "string")
    {:ok, live} = Client.start_link(transport: stdio(revision, [tool]))
    assert {:ok, bytes} = Client.snapshot(live)
    assert_received {:stdio_initialize, @legacy}

    {send_fun, ref} = stdio(revision, [tool])
    {:ok, pinned} = Client.start_link(pinned: bytes, transport: {send_fun, ref})
    assert {:ok, [echo]} = Client.tools(pinned)
    refute_received {:stdio_initialize, _}
    assert :ok = Client.reconnect(pinned)
    assert_received {:stdio_initialize, ^revision}
    assert {:ok, "hello"} = echo.call.(%{"value" => "hello"})

    message = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/tools/list_changed"})
    send(pinned, {ref, {:data, message <> "\n"}})
    assert {:error, :mcp_catalogue_unverified} = echo.call.(%{"value" => "hello"})
    assert :ok = Client.reconnect(pinned)
    assert {:ok, "hello"} = echo.call.(%{"value" => "hello"})

    {:ok, wrong} = Client.start_link(pinned: bytes, transport: stdio(@legacy, [tool]))
    assert {:error, :mcp_protocol_binding_mismatch} = Client.reconnect(wrong)
    assert {:error, :mcp_catalogue_unverified} = Client.call_tool(wrong, "echo", %{})
  end

  test "an explicit false allows startup without a pinned snapshot" do
    opts = [transport: stdio(@legacy, [spec("echo", "Available", "string")])]

    assert_raise ArgumentError, ~r/:connect_on_start/, fn ->
      Client.start_link([connect_on_start: true] ++ opts)
    end

    assert {:ok, client} = Client.start_link([connect_on_start: false] ++ opts)
    assert {:ok, [echo]} = Client.tools(client)
    assert_received {:stdio_initialize, @legacy}
    assert {:ok, "ready"} = echo.call.(%{"value" => "ready"})
    assert :ok = Client.close(client)
  end

  test "a supervised pinned stdio client verifies on startup and after child restart" do
    tool = spec("echo", "Reviewed", "string")
    {:ok, live} = Client.start_link(transport: stdio(@legacy, [tool]))
    assert {:ok, bytes} = Client.snapshot(live)
    assert :ok = Client.close(live)
    assert_received {:stdio_initialize, @legacy}

    opts = [
      name: __MODULE__.Pinned,
      pinned: bytes,
      transport: stdio(@legacy, [tool]),
      connect_on_start: true
    ]

    start_supervised!({Client, opts})
    assert_received {:stdio_initialize, @legacy}
    assert {:ok, [echo]} = Client.tools(__MODULE__.Pinned)
    assert {:ok, "ready"} = echo.call.(%{"value" => "ready"})

    stop_supervised!(Client)
    assert {:error, :unavailable} = echo.call.(%{"value" => "closed"})
    start_supervised!({Client, opts})
    assert_received {:stdio_initialize, @legacy}

    assert {:ok, "restarted"} =
             Client.call_tool(__MODULE__.Pinned, "echo", %{"value" => "restarted"})
  end

  test "pinned startup rejects drift without leaving a registered client" do
    tool = spec("echo", "Reviewed", "string")
    {:ok, live} = Client.start_link(transport: stdio(@legacy, [tool]))
    assert {:ok, bytes} = Client.snapshot(live)
    assert :ok = Client.close(live)

    opts = [
      name: __MODULE__.Drift,
      pinned: bytes,
      transport: stdio(@legacy, [spec("echo", "Changed", "string")]),
      connect_on_start: true
    ]

    assert {:error, {:mcp_catalogue_drift, %{changed: ["echo"]}}} = Client.start_link(opts)
    assert Process.whereis(__MODULE__.Drift) == nil

    assert {:ok, serve} = Client.start_link(Keyword.put(opts, :on_drift, :serve_pinned))
    assert {:ok, [%{description: "Reviewed"}]} = Client.tools(serve)
    assert {:ok, "confirmed"} = Client.call_tool(serve, "echo", %{"value" => "confirmed"})
    assert :ok = Client.close(serve)
  end

  test "pinned HTTP startup closes an established session on verification failure" do
    tool = spec("echo", "Reviewed", "string")
    peer = start_supervised!({MCPHTTPServer, owner: self(), handler: handler([tool])})
    opts = http_options(peer, @legacy)
    {:ok, live} = Client.start_link(opts)
    assert {:ok, bytes} = Client.snapshot(live)
    assert :ok = Client.close(live)

    assert :ok = MCPHTTPServer.handler(peer, handler([%{tool | "description" => "Changed"}]))

    assert {:error, {:mcp_catalogue_drift, %{changed: ["echo"]}}} =
             Client.start_link([pinned: bytes, connect_on_start: true] ++ opts)

    assert %{method: "DELETE", headers: %{"mcp-session-id" => "fixture-session"}} =
             List.last(MCPHTTPServer.journal(peer))
  end

  test "a pinned stdio client exits when its parent dies during initialize" do
    {:ok, live} = Client.start_link(transport: stdio(@legacy, []))
    assert {:ok, bytes} = Client.snapshot(live)
    test = self()
    ref = make_ref()

    # A real stdio Port enables trap_exit. Leave initialize pending at that boundary.
    send_fun = fn ^ref, _ ->
      Process.flag(:trap_exit, true)
      send(test, :initializing)
      :ok
    end

    parent =
      spawn(fn ->
        {:ok, pinned} = Client.start_link(pinned: bytes, transport: {send_fun, ref})
        send(test, {:pinned, pinned})
        Client.reconnect(pinned)
      end)

    assert_receive {:pinned, pinned}
    on_exit(fn -> if Process.alive?(pinned), do: Client.close(pinned) end)
    monitor = Process.monitor(pinned)
    assert_receive :initializing
    Process.exit(parent, :shutdown)
    assert_receive {:DOWN, ^monitor, :process, ^pinned, :shutdown}
  end

  defp other_revision(@july), do: @legacy
  defp other_revision(@legacy), do: @july

  defp spec(name, description, type) do
    %{
      "name" => name,
      "description" => description,
      "inputSchema" => %{"type" => "object", "properties" => %{"value" => %{"type" => type}}},
      "annotations" => %{"readOnlyHint" => true},
      "_meta" => %{"private-peer-metadata" => true}
    }
  end

  defp handler(tools) do
    fn
      %{json: %{"method" => "tools/list"}} = request ->
        response(request, %{"tools" => tools})

      %{json: %{"method" => "tools/call", "params" => %{"arguments" => %{"value" => value}}}} =
          request ->
        response(request, %{"content" => [%{"type" => "text", "text" => value}]})

      request ->
        fallback(request)
    end
  end

  defp paginated(first, last) do
    fn
      %{json: %{"method" => "tools/list", "params" => %{"cursor" => "last"}}} = request ->
        response(request, %{"tools" => [last], "ttlMs" => 60_000, "cacheScope" => "private"})

      %{json: %{"method" => "tools/list"}} = request ->
        response(request, %{
          "tools" => [first],
          "nextCursor" => "last",
          "ttlMs" => 60_000,
          "cacheScope" => "private"
        })

      request ->
        fallback(request)
    end
  end

  defp fallback(%{json: %{"method" => "server/discover"}} = request) do
    response(request, %{"supportedVersions" => [@july], "capabilities" => %{"tools" => %{}}})
  end

  defp fallback(request), do: MCPHTTPServer.normal(request)

  defp response(%{json: %{"id" => id}, headers: %{"mcp-protocol-version" => @july}}, result),
    do: MCPHTTPServer.json(id, Modern.result(result))

  defp response(%{json: %{"id" => id}}, result), do: MCPHTTPServer.json(id, result)

  defp http_options(peer, revision) do
    endpoint = %{"id" => "loopback", "version" => "1"}
    principal = %{"id" => "fixture", "version" => "1"}

    [
      transport: :streamable_http,
      url: MCPHTTPServer.url(peer),
      protocol_version: revision,
      continuation_binding: %{endpoint: endpoint, principal: principal},
      headers_provider: fn _ -> {:ok, principal, []} end
    ]
  end

  defp stdio(revision, tools) do
    owner = self()
    ref = make_ref()

    send_fun = fn ^ref, bytes ->
      request = bytes |> IO.iodata_to_binary() |> Jason.decode!()

      case request do
        %{"id" => id, "method" => "initialize", "params" => %{"protocolVersion" => requested}} ->
          send(owner, {:stdio_initialize, requested})
          stdio_reply(ref, id, MCPInitialize.result(%{"protocolVersion" => revision}))

        %{"id" => id, "method" => "tools/list"} ->
          stdio_reply(ref, id, %{"tools" => tools})

        %{"id" => id, "method" => "tools/call", "params" => %{"arguments" => %{"value" => value}}} ->
          stdio_reply(ref, id, %{"content" => [%{"type" => "text", "text" => value}]})

        %{"method" => "notifications/initialized"} ->
          :ok
      end
    end

    {send_fun, ref}
  end

  defp stdio_reply(ref, id, result) do
    bytes = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result})
    send(self(), {ref, {:data, bytes <> "\n"}})
  end

  defp attach_telemetry do
    id = make_ref()
    :ok = :telemetry.attach(id, @drift, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def forward(event, counts, metadata, owner), do: send(owner, {event, counts, metadata})
end
