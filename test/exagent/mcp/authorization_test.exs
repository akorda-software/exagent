defmodule ExAgent.MCP.AuthorizationTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  alias ExAgent.MCP.{Client, Server}
  alias ExAgent.MCP.Server.Plug, as: Endpoint
  alias ExAgent.Test.MCPHTTPServer, as: Peer
  alias ExAgent.Test.MCPServerEndpoint

  @principal %{"id" => "notes-user", "version" => "1"}
  @metadata "https://mcp.example.test/.well-known/oauth-protected-resource/mcp"

  setup do
    pool = __MODULE__.Pool
    start_supervised!({Finch, name: pool, pools: %{default: [protocols: [:http1]]}})
    peer = start_supervised!({Peer, owner: self()})
    %{pool: pool, peer: peer, url: Peer.url(peer)}
  end

  for profile <- [:finch, :provider] do
    test "startup reads the final Bearer challenge with #{profile}", %{peer: peer} = context do
      metadata = @metadata <> "?purpose=read,write"

      header =
        ~s(Digest realm="gateway, \\"notes\\"", Bearer realm="legacy", bEaReR ) <>
          ~s(ReSoUrCe_MeTaDaTa="#{metadata}", SCOPE="notes:read notes:write", ERROR=invalid_token, ) <>
          ~s(error_description="private diagnostic")

      Peer.handler(peer, fn _ ->
        {:informational, [{103, [{"www-authenticate", "Bearer scope=interim"}]}],
         {401, [{"WWW-Authenticate", "Negotiate abc=="}, {"WWW-Authenticate", header}],
          "Discard this response body."}}
      end)

      transport =
        case unquote(profile) do
          :finch ->
            [finch: context.pool, protocol_version: "2025-06-18"]

          :provider ->
            [headers_provider: fn _ -> {:ok, @principal, []} end, protocol_version: "2026-07-28"]
        end

      assert {:error,
              {:authorization_required,
               %{
                 resource_metadata: ^metadata,
                 scope: "notes:read notes:write",
                 error: "invalid_token"
               }}} =
               Client.start_link(options(context, [max_response_bytes: 1] ++ transport))

      assert [%{method: "POST", path: "/mcp"}] = Peer.journal(peer)
    end
  end

  test "only valid Bearer challenges change the ordinary HTTP denial", %{peer: peer} = context do
    client = start_supervised!({Client, options(context, finch: context.pool)})

    for {status, headers, reason} <- [
          {401, [], :unauthorized},
          {403, [{"www-authenticate", ~s(Basic realm="bearer scope=privileged")}], :forbidden},
          {401, [{"www-authenticate", ~s(Bearer scope="notes:read)}], :unauthorized},
          {403, [{"www-authenticate", "Bearer scope=one, ScOpE=two"}], :forbidden},
          {401, [{"www-authenticate", "Bearer"}],
           {:authorization_required, %{resource_metadata: nil, scope: nil, error: nil}}},
          {401,
           [
             {"www-authenticate",
              ~s(Bearer resource_metadata="https://name:value@local.test/", scope=notes)}
           ], {:authorization_required, %{resource_metadata: nil, scope: "notes", error: nil}}}
        ] do
      Peer.handler(peer, fn _ -> {status, headers, ""} end)
      assert {:error, ^reason} = Client.call_tool(client, "echo", %{})
    end
  end

  test "a malformed tail invalidates one challenge field and empty list elements are tolerated",
       %{peer: peer} = context do
    client = start_supervised!({Client, options(context, finch: context.pool)})
    first = ~s(Bearer resource_metadata="#{@metadata}", error="invalid_token")
    second = "Bearer scope=another"

    for {values, expected} <- [
          {[first <> ", @@@bad"], :unauthorized},
          {[first <> ", @@@bad", second],
           {:authorization_required, %{resource_metadata: nil, scope: "another", error: nil}}},
          {[
             "Bearer , , resource_metadata=\"#{@metadata}\",, error=invalid_token, , Basic realm=notes,"
           ],
           {:authorization_required,
            %{resource_metadata: @metadata, scope: nil, error: "invalid_token"}}}
        ] do
      headers = Enum.map(values, &{"www-authenticate", &1})
      Peer.handler(peer, fn _ -> {401, headers, ""} end)
      assert {:error, ^expected} = Client.call_tool(client, "echo", %{})
    end
  end

  test "authorization uses the same aggregate response header cap", %{peer: peer} = context do
    client =
      start_supervised!({Client, options(context, finch: context.pool, max_header_bytes: 512)})

    Peer.handler(peer, fn _ ->
      {403,
       [
         {"www-authenticate",
          ~s(Bearer resource_metadata="#{@metadata}", error=insufficient_scope)},
         {"x-padding", String.duplicate("x", 512)}
       ], ""}
    end)

    assert {:error, :header_byte_limit} = Client.call_tool(client, "echo", %{})
  end

  test "an incomplete 401 response leaves a dispatched tool unconfirmed",
       %{peer: peer} =
         context do
    client = start_supervised!({Client, options(context, finch: context.pool)})

    Peer.handler(peer, fn _ ->
      {:plug,
       fn socket ->
         :ok =
           :gen_tcp.send(
             socket,
             "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer scope=notes\r\n"
           )

         :disconnect
       end}
    end)

    assert {:error, {:result_unconfirmed, :http_transport_error}} =
             Client.call_tool(client, "echo", %{})

    assert [_] = tool_requests(peer)
  end

  test "the host rotates credentials and makes a single explicit retry",
       %{peer: peer, url: url} =
         context do
    server = start_supervised!({Server, tools: [MCPServerEndpoint.echo()]})
    credentials = start_supervised!({Agent, fn -> [] end})
    provider = fn _ -> {:ok, @principal, Agent.get(credentials, & &1)} end

    Peer.handler(
      peer,
      MCPServerEndpoint.handler(server,
        protocol_version: "2026-07-28",
        protected_resource: [
          resource: url,
          authorization_servers: ["https://issuer.example.test"],
          scopes_supported: ["notes:read"]
        ],
        authorize: &authorize/1
      )
    )

    opts = options(context, protocol_version: "2026-07-28", headers_provider: provider)
    metadata = String.replace_suffix(url, "/mcp", "/.well-known/oauth-protected-resource/mcp")

    assert {:error,
            {:authorization_required,
             %{resource_metadata: ^metadata, scope: "notes:read", error: nil}}} =
             Client.start_link(opts)

    assert [%{json: %{"method" => "server/discover"}}] = Peer.journal(peer)

    assert {:ok, %{status: 200, body: body}} =
             Finch.request(Finch.build(:get, metadata), context.pool)

    assert Jason.decode!(body) == %{
             "resource" => url,
             "authorization_servers" => ["https://issuer.example.test"],
             "scopes_supported" => ["notes:read"],
             "bearer_methods_supported" => ["header"]
           }

    Agent.update(credentials, fn _ -> [{"authorization", "Bearer read"}] end)
    client = start_supervised!({Client, opts})

    assert {:error,
            {:authorization_required,
             %{
               resource_metadata: ^metadata,
               scope: "notes:read notes:write",
               error: "insufficient_scope"
             }}} =
             Client.call_tool(client, "echo", %{"text" => "hello"})

    assert [%{headers: %{"authorization" => "Bearer read"}}] = tool_requests(peer)

    Agent.update(credentials, fn _ -> [{"authorization", "Bearer write"}] end)
    assert {:ok, text} = Client.call_tool(client, "echo", %{"text" => "hello"})
    assert Jason.decode!(text) == %{"text" => "hello", "actor" => "notes-user"}

    assert Enum.map(tool_requests(peer), & &1.headers["authorization"]) ==
             ["Bearer read", "Bearer write"]
  end

  test "the well-known root is public and denies other methods" do
    owner = self()

    config =
      Endpoint.init(
        server: self(),
        authorize: fn _ ->
          send(owner, :verifier_called)
          {:error, :invalid_token}
        end,
        protected_resource: [
          resource: "https://notes.example.test",
          authorization_servers: ["https://issuer.example.test/auth"]
        ]
      )

    path = "/.well-known/oauth-protected-resource"
    assert %{status: 200, resp_body: body} = Endpoint.call(Plug.Test.conn(:get, path), config)

    assert Jason.decode!(body) == %{
             "resource" => "https://notes.example.test",
             "authorization_servers" => ["https://issuer.example.test/auth"],
             "bearer_methods_supported" => ["header"]
           }

    assert %{status: 404} = Endpoint.call(Plug.Test.conn(:get, path <> "?other=resource"), config)
    assert %{status: 405} = response = Endpoint.call(Plug.Test.conn(:post, path), config)
    assert get_resp_header(response, "allow") == ["GET"]
    refute_received :verifier_called

    invalid = Plug.Test.conn(:post, "/") |> put_req_header("authorization", "Bearer expired")
    assert %{status: 401} = challenge = Endpoint.call(invalid, config)
    assert_received :verifier_called

    assert get_resp_header(challenge, "www-authenticate") == [
             ~s(Bearer resource_metadata="https://notes.example.test#{path}", error="invalid_token")
           ]

    forbidden = invalid |> put_req_header("origin", "https://unknown.example.test")
    assert %{status: 403} = rejection = Endpoint.call(forbidden, config)
    assert get_resp_header(rejection, "www-authenticate") == []
    refute_received :verifier_called
  end

  test "invalid discovery configuration fails before serving requests" do
    options = [
      resource: "https://notes.example.test/mcp",
      authorization_servers: ["https://issuer.example.test"]
    ]

    for {key, value} <- [
          {:resource, "http://notes.example.test/mcp"},
          {:resource, "https://notes.example.test/mcp#fragment"},
          {:authorization_servers, []},
          {:authorization_servers, ["https://issuer.example.test?secret=fixture"]},
          {:scopes_supported, ["read\r\nother: forged"]}
        ] do
      assert_raise ArgumentError, ~r/:#{key}/, fn ->
        Endpoint.init(
          server: self(),
          authorize: fn _ -> flunk("configuration must fail before verification") end,
          protected_resource: Keyword.put(options, key, value)
        )
      end
    end
  end

  test "a challenge on a legacy SSE control POST leaves the tool outcome uncertain",
       %{peer: peer} = context do
    client = start_supervised!({Client, options(context, finch: context.pool)})

    Peer.handler(peer, fn
      %{json: %{"method" => "tools/call"}} ->
        ping = ~s({"jsonrpc":"2.0","id":"server-ping","method":"ping"})
        {:stream, ["data: " <> ping <> "\n\n"], :hold}

      %{json: %{"id" => "server-ping"}} ->
        {401,
         [{"www-authenticate", ~s(Bearer resource_metadata="#{@metadata}", error=invalid_token)}],
         ""}
    end)

    assert {:error,
            {:result_unconfirmed,
             {:authorization_required,
              %{resource_metadata: @metadata, scope: nil, error: "invalid_token"}}}} =
             Client.call_tool(client, "echo", %{})

    assert [_] = tool_requests(peer)
  end

  defp options(context, rest),
    do:
      Keyword.put_new(
        [transport: :streamable_http, url: context.url] ++ rest,
        :protocol_version,
        "2025-06-18"
      )

  defp tool_requests(peer),
    do: Enum.filter(Peer.journal(peer), &match?(%{"method" => "tools/call"}, &1.json))

  defp authorize(conn) do
    case {get_req_header(conn, "authorization"), get_req_header(conn, "mcp-method")} do
      {[], _} ->
        {:error, {:unauthenticated, ["notes:read"]}}

      {["Bearer write"], _} ->
        {:ok, "notes-user"}

      {["Bearer read"], ["tools/call"]} ->
        {:error, {:insufficient_scope, ["notes:read", "notes:write"]}}

      {["Bearer read"], _} ->
        {:ok, "notes-user"}

      _ ->
        {:error, :invalid_token}
    end
  end
end
