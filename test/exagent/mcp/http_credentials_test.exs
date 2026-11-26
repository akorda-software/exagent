defmodule ExAgent.MCP.HTTPCredentialsTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias ExAgent.MCP.{Client, Server}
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
  end

  def finch_event(_, _, metadata, owner), do: send(owner, {:finch, metadata})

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
