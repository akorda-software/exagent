defmodule ExAgent.MCP.JulySDKProbe do
  use ExUnit.Case

  alias ExAgent.MCP.{Client, Server}
  alias ExAgent.Test.{MCPHTTPServer, MCPServerEndpoint}
  alias ExAgent.Tool

  @version "2026-07-28"
  @authorization {"authorization", "Bearer local-fixture"}

  test "official TypeScript client discovers and uses a round-robin ExAgent endpoint" do
    routed =
      Tool.new(
        name: "routed",
        parameters_json_schema: %{
          type: "object",
          properties: %{
            nested: %{
              type: "object",
              properties: %{label: %{type: "string", "x-mcp-header": "Label"}}
            }
          }
        },
        call: fn ctx, %{"nested" => %{"label" => label}} ->
          %{"actor" => ctx.deps, "label" => label}
        end
      )

    handlers =
      for id <- [:first, :second] do
        server =
          start_supervised!(
            {Server,
             page_size: 1,
             tools: [routed, MCPServerEndpoint.echo()],
             resources: [%{name: "Note", uri: "memo:note", text: "offline"}],
             prompts: [%{name: "visión", messages: [%{role: "user", text: "Review."}]}]},
            id: id
          )

        MCPServerEndpoint.handler(server, protocol_version: @version, authorize: &authenticate/1)
      end

    counter = :atomics.new(1, [])

    peer =
      start_supervised!(
        {MCPHTTPServer,
         owner: self(),
         handler: fn request ->
           handler = Enum.at(handlers, rem(:atomics.add_get(counter, 1, 1), 2))
           handler.(request)
         end}
      )

    {output, status} =
      System.cmd(env(), node_args(["client", MCPHTTPServer.url(peer)]), stderr_to_stdout: true)

    assert status == 0, output
    journal = MCPHTTPServer.journal(peer)

    assert Enum.map(journal, & &1.json["method"]) ==
             ~w(server/discover tools/list tools/list tools/call resources/read prompts/get)

    assert Enum.all?(journal, fn request ->
             request.method == "POST" and request.headers["mcp-session-id"] == nil and
               request.headers["authorization"] == elem(@authorization, 1) and
               request.headers["mcp-protocol-version"] == @version and
               request.headers["mcp-method"] == request.json["method"]
           end)

    call = Enum.find(journal, &(&1.json["method"] == "tools/call"))
    assert call.headers["mcp-param-label"] == "=?base64?#{Base.encode64(" café\n")}?="
  end

  for mode <- ["json", "sse"] do
    test "ExAgent client uses the official TypeScript server over #{mode}" do
      {peer, url} = server(unquote(mode))

      start_supervised!({Finch, name: __MODULE__.Pool, pools: %{default: [protocols: [:http1]]}})

      config = [
        transport: :streamable_http,
        finch: __MODULE__.Pool,
        url: url,
        protocol_version: @version
      ]

      assert {:error, :unauthorized} = Client.start_link(config)
      assert {:ok, client} = Client.start_link([headers: [@authorization]] ++ config)
      assert {:ok, [tool]} = Client.tools(client)
      assert tool.name == "routed"
      args = %{"nested" => %{"label" => "=?base64?literal?="}, "enabled" => false, "number" => -7}

      assert {:ok, text} = tool.call.(args)
      assert Jason.decode!(text) == ["=?base64?literal?=", false, -7]

      assert {:ok, text} =
               Client.call_tool(client, "routed", %{
                 nested: %{label: " café\n"},
                 enabled: true,
                 number: 42
               })

      assert Jason.decode!(text) == [" café\n", true, 42]
      assert :ok = Client.close(client)

      Port.command(peer, "stop\n")
      assert_receive {^peer, {:exit_status, 0}}, 5_000
    end
  end

  defp authenticate(conn) do
    case Plug.Conn.get_req_header(conn, elem(@authorization, 0)) do
      ["Bearer local-fixture"] -> {:ok, "local-reader"}
      _ -> {:error, :credentials}
    end
  end

  defp server(mode) do
    peer =
      Port.open({:spawn_executable, env()}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        {:line, 4096},
        {:args, node_args(["server", mode])}
      ])

    assert_receive {^peer, {:data, {:eol, "READY " <> url}}}, 5_000
    {peer, url}
  end

  defp env, do: System.find_executable("env") || raise("env was not found")

  defp node_args(args),
    do: ["-i", System.fetch_env!("MCP_TS_NODE"), System.fetch_env!("MCP_TS_PEER") | args]
end
