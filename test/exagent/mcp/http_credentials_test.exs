defmodule ExAgent.MCP.HTTPCredentialsTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias ExAgent.MCP.{Client, Server}
  alias ExAgent.MCP.StreamableHTTP.Direct
  alias ExAgent.Test.{DocumentationSnippet, MCPHTTPServer, MCPServerEndpoint}

  @principal %{"id" => "inventory-reader", "version" => "1"}
  @secret "synthetic-mcp-credential-error"
  @finch_events for step <- [:request, :queue, :send, :recv],
                    phase <- [:start, :stop, :exception],
                    do: [:finch, step, phase]

  for version <- ["2025-06-18", "2026-07-28"] do
    test "the local rotation recipe runs with MCP #{version}" do
      version = unquote(version)
      server = start_supervised!({Server, tools: [MCPServerEndpoint.echo()]})

      handler =
        MCPServerEndpoint.handler(server,
          protocol_version: version,
          authorize: fn conn ->
            case Plug.Conn.get_req_header(conn, "authorization") do
              ["Bearer " <> token] when token in ["local-first", "local-rotated"] ->
                {:ok, "inventory-reader"}

              _ ->
                {:error, :unauthorized}
            end
          end
        )

      peer = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})
      telemetry = {__MODULE__, make_ref()}
      :ok = :telemetry.attach_many(telemetry, @finch_events, &__MODULE__.finch_event/4, self())
      on_exit(fn -> :telemetry.detach(telemetry) end)

      snippet = DocumentationSnippet.block("docs/guides/mcp.md", "## Rotate HTTP credentials")

      assert {{{:ok, first}, {:ok, second}}, _} =
               DocumentationSnippet.eval(snippet,
                 url: MCPHTTPServer.url(peer),
                 protocol_version: version
               )

      assert first == %{"text" => "before", "actor" => "inventory-reader"}
      assert second == %{"text" => "after", "actor" => "inventory-reader"}
      refute_received {:finch, _}

      journal = MCPHTTPServer.journal(peer)
      [first, second] = tool_requests(peer)
      assert first.headers["authorization"] == "Bearer local-first"
      assert second.headers["authorization"] == "Bearer local-rotated"

      if version == "2025-06-18" do
        [init, ready, list, ^first, ^second, delete] = journal
        assert init.json["method"] == "initialize"
        assert ready.json["method"] == "notifications/initialized"
        assert delete.method == "DELETE"
        session = ready.headers["mcp-session-id"]
        assert is_binary(session)

        assert Enum.map([list, first, second, delete], & &1.headers["mcp-session-id"]) ==
                 [session, session, session, session]

        assert Enum.map([init, ready, list, delete], & &1.headers["authorization"]) ==
                 [
                   "Bearer local-first",
                   "Bearer local-first",
                   "Bearer local-first",
                   "Bearer local-rotated"
                 ]
      else
        assert Enum.map(journal, & &1.json["method"]) ==
                 ~w(server/discover tools/list tools/call tools/call)

        assert Enum.all?(journal, &is_nil(&1.headers["mcp-session-id"]))
      end
    end

    test "worker timeout receipts follow the upload gate for MCP #{version}" do
      version = unquote(version)
      server = start_supervised!({Server, tools: [MCPServerEndpoint.echo()]})
      endpoint = MCPServerEndpoint.handler(server, protocol_version: version)

      handler = fn
        %{json: %{"method" => "tools/call"}} -> :hold
        request -> endpoint.(request)
      end

      peer = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})
      owner = self()
      held = :atomics.new(1, [])

      client =
        start_supervised!(
          {Client,
           transport: :streamable_http,
           url: MCPHTTPServer.url(peer),
           protocol_version: version,
           headers_provider: fn _ ->
             if :atomics.get(held, 1) == 1 do
               send(owner, {:before_upload, self()})
               receive do: (:release -> :ok)
             end

             valid_headers()
           end}
        )

      {:ok, [tool]} = Client.tools(client)
      legacy? = version == "2025-06-18"
      before = MCPHTTPServer.journal(peer)

      call = fn text ->
        if legacy?,
          do: Client.call_tool(client, "echo", %{"text" => text}),
          else: tool.call.(%{"text" => text})
      end

      :atomics.put(held, 1, 1)
      pre = Task.async(fn -> call.("before upload") end)
      assert_receive {:before_upload, worker}, 2_000
      monitor = Process.monitor(worker)
      worker_timeout(client)

      assert {:error, :http_pre_dispatch_timeout} = Task.await(pre)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 2_000
      assert %{pending: %{}, controls: %{}} = :sys.get_state(client)
      assert MCPHTTPServer.journal(peer) == before

      :atomics.put(held, 1, 0)
      post = Task.async(fn -> call.("after upload") end)

      assert_receive {:mcp_request, ^peer, connection,
                      %{json: %{"method" => "tools/call", "id" => id}}},
                     2_000

      worker_timeout(client)

      unknown =
        if legacy?, do: {:error, {:result_unconfirmed, :timeout}}, else: {:unknown, :timeout}

      assert Task.await(post) == unknown
      assert_receive {:mcp_socket_closed, ^peer, ^connection}, 2_000
      assert [%{json: %{"id" => ^id}}] = tool_requests(peer)

      if legacy? do
        assert_receive {:mcp_request, ^peer, _,
                        %{
                          json: %{
                            "method" => "notifications/cancelled",
                            "params" => %{"requestId" => ^id}
                          }
                        }},
                       2_000
      else
        assert %{controls: %{}} = :sys.get_state(client)
      end
    end
  end

  test "Finch request telemetry keeps the static headers but omits the response accumulator" do
    pool = __MODULE__.Pool
    start_supervised!({Finch, name: pool, pools: %{default: [protocols: [:http1]]}})
    server = start_supervised!({Server, tools: [MCPServerEndpoint.echo()]})

    peer =
      start_supervised!(
        {MCPHTTPServer, owner: self(), handler: MCPServerEndpoint.handler(server)}
      )

    client =
      start_supervised!(
        {Client,
         transport: :streamable_http,
         url: MCPHTTPServer.url(peer),
         finch: pool,
         headers: [{"authorization", "Bearer " <> @secret}]}
      )

    handler = {__MODULE__, make_ref()}

    capture = fn event, _, metadata, owner ->
      if metadata[:name] == pool, do: send(owner, {event, metadata})
    end

    :ok = :telemetry.attach_many(handler, @finch_events, capture, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, result} =
             Client.call_tool(client, "echo", %{"text" => "private argument"})

    assert %{"text" => "private argument"} = Jason.decode!(result)

    token = "Bearer " <> @secret

    assert_receive {[:finch, :request, :stop],
                    %{request: %{headers: headers}, result: {:ok, result}}}

    assert {"authorization", token} in headers
    assert is_reference(result)
    assert [%{headers: %{"authorization" => ^token}}] = tool_requests(peer)
  end

  def finch_event(_, _, metadata, owner), do: send(owner, {:finch, metadata})

  test "an expired upload leaves the credential gate available to abandon" do
    gate = Direct.new_gate()
    refute Direct.claim_upload(gate, System.monotonic_time(:millisecond))
    refute Direct.abandon(gate)
    refute Direct.claim_upload(gate, System.monotonic_time(:millisecond) + 60_000)
  end

  test "callback values are validated before upload and diagnostics stay fixed" do
    {peer, client, credentials} = client()
    start = MCPHTTPServer.journal(peer)

    log =
      capture_log(fn ->
        for {answer, reason} <- [
              {fn -> {:error, @secret} end, :unavailable},
              {fn -> raise @secret end, :unavailable},
              {fn -> throw(@secret) end, :unavailable},
              {fn -> exit(@secret) end, :unavailable},
              {fn -> @secret end, :invalid},
              {fn -> {:ok, %{@principal | "id" => "other"}, []} end, :principal_mismatch},
              {fn -> {:ok, %{token: @secret}, []} end, :invalid},
              {fn -> {:ok, @principal, [{"MCP-Session-ID", @secret}]} end, :invalid},
              {fn -> {:ok, @principal, [{"mcp-param-address", @secret}]} end, :invalid},
              {fn -> {:ok, @principal, [{"authorization", @secret <> "\r\nX: y"}]} end, :invalid},
              {fn ->
                 {:ok, @principal, [{"Authorization", @secret}, {"authorization", @secret}]}
               end, :invalid},
              {fn -> {:ok, @principal, [{"authorization", String.duplicate(@secret, 1000)}]} end,
               :invalid},
              {fn -> {:ok, @principal, [{"authorization", @secret} | @secret]} end, :invalid}
            ] do
          Agent.update(credentials, fn _ -> answer end)
          assert {:error, {:mcp_headers, ^reason}} = Client.call_tool(client, "echo", %{})
        end
      end)

    refute log =~ @secret
    assert MCPHTTPServer.journal(peer) == start
    assert :sys.get_state(client).pending == %{}
  end

  test "callback stalls outside the owner and expires before its request or cancellation can send" do
    {peer, client, credentials} = client()
    owner = self()
    :sys.replace_state(client, &%{&1 | timeout: 300})

    Agent.update(credentials, fn _ ->
      fn ->
        send(owner, {:credential_worker, self()})

        receive do
          :release -> valid_headers()
        end
      end
    end)

    slow = Task.async(fn -> Client.call_tool(client, "echo", %{"text" => "expired"}) end)
    assert_receive {:credential_worker, worker}, 1_000
    ref = Process.monitor(worker)

    Agent.update(credentials, fn _ -> &valid_headers/0 end)
    assert {:ok, "ready"} = Client.call_tool(client, "echo", %{"text" => "ready"})

    assert {:error, :http_pre_dispatch_timeout} = Task.await(slow)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 1_000
    send(worker, :release)
    assert [%{json: %{"params" => %{"arguments" => %{"text" => "ready"}}}}] = tool_requests(peer)

    refute Enum.any?(
             MCPHTTPServer.journal(peer),
             &(&1.json["method"] == "notifications/cancelled")
           )

    assert %{pending: %{}, controls: %{}, workers: %{}} = :sys.get_state(client)
  end

  test "the callback and static transport options fail closed at construction" do
    base = [transport: :streamable_http, url: "http://127.0.0.1:1/mcp"]
    callback = fn _ -> flunk("must not run") end

    assert_raise ArgumentError, ~r/:headers_provider/, fn ->
      Client.start_link(base ++ [headers_provider: @secret])
    end

    assert_raise ArgumentError, ~r/:finch/, fn ->
      Client.start_link(base ++ [headers_provider: callback, finch: Finch])
    end

    assert_raise ArgumentError, ~r/:headers/, fn ->
      Client.start_link(base ++ [headers_provider: callback, headers: []])
    end
  end

  test "a credential error on a legacy SSE reply leaves the original effect unconfirmed" do
    {peer, client, credentials} = client()

    MCPHTTPServer.handler(peer, fn
      %{json: %{"method" => "tools/call", "id" => id}} ->
        Agent.update(credentials, fn _ -> fn -> {:error, @secret} end end)
        ping = %{"jsonrpc" => "2.0", "method" => "ping", "id" => "control"}
        result = %{"content" => [%{"type" => "text", "text" => "complete"}]}
        terminal = %{"jsonrpc" => "2.0", "id" => id, "result" => result}
        stream = Enum.map([ping, terminal], &("data: " <> Jason.encode!(&1) <> "\n\n"))
        {:stream, stream, :hold}

      req ->
        MCPHTTPServer.normal(req)
    end)

    assert {:error, {:result_unconfirmed, {:mcp_headers, :unavailable}}} =
             Client.call_tool(client, "echo", %{})

    assert [%{json: %{"method" => "tools/call"}}] = tool_requests(peer)
    refute Enum.any?(MCPHTTPServer.journal(peer), &(&1.json["id"] == "control"))
    assert %{pending: %{}, controls: %{}} = :sys.get_state(client)
  end

  defp valid_headers, do: {:ok, @principal, [{"authorization", "Bearer local"}]}

  defp worker_timeout(client) do
    %{pending: pending, generation: generation} = :sys.get_state(client)
    [{id, %{worker: worker, deadline: deadline}}] = Map.to_list(pending)
    # Deliver the transport result before the client's own timer can mask it.
    assert System.monotonic_time(:millisecond) < deadline
    send(client, {:mcp_http, generation, id, worker, {:error, :timeout}})
  end

  defp client do
    peer = start_supervised!({MCPHTTPServer, owner: self()})
    credentials = start_supervised!({Agent, fn -> &valid_headers/0 end})
    owner = self()

    provider = fn %{principal: @principal, deadline: deadline} ->
      assert System.monotonic_time(:millisecond) < deadline
      assert owner != self()
      Agent.get(credentials, & &1).()
    end

    {:ok, client} =
      Client.start_link(
        transport: :streamable_http,
        url: MCPHTTPServer.url(peer),
        protocol_version: "2025-06-18",
        headers_provider: provider,
        continuation_binding: %{
          endpoint: %{"id" => "inventory", "version" => "1"},
          principal: @principal
        }
      )

    Process.unlink(client)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client, :normal) end)
    {peer, client, credentials}
  end

  defp tool_requests(peer),
    do: Enum.filter(MCPHTTPServer.journal(peer), &(&1.json["method"] == "tools/call"))
end
