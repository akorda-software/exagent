defmodule ExAgent.MCP.PinnedSDKProbe do
  use ExUnit.Case

  alias ExAgent.MCP.{Client, Snapshot}

  @version "2026-07-28"
  @reviewed "Reviewed note"

  test "the official SDK restarts with description drift and then incompatible input drift" do
    {original, port} = start_peer("original", "0")
    {:ok, live} = Client.start_link(options(port))
    assert {:ok, bytes} = Client.snapshot(live)
    assert {:ok, %{"revision" => @version}} = Snapshot.decode(bytes)
    assert :ok = Client.close(live)
    stop_peer(original)

    {:ok, client} = Client.start_link([pinned: bytes, on_drift: :serve_pinned] ++ options(port))
    assert {:ok, tools} = Client.tools(client)
    note = Enum.find(tools, &(&1.name == "note"))
    quantity = Enum.find(tools, &(&1.name == "quantity"))
    assert note.description == @reviewed
    assert {:error, :mcp_catalogue_unverified} = quantity.call.(%{"value" => "7"})

    {description, ^port} = start_peer("description", port)

    assert {:ok, {:mcp_catalogue_drift, %{revision: @version, changed: ["note"]}}} =
             Client.reconnect(client)

    assert {:ok, fresh_tools} = Client.tools(client)
    assert Enum.find(fresh_tools, &(&1.name == "note")).description == @reviewed
    assert {:ok, "7"} = quantity.call.(%{"value" => "7"})
    assert_receive {^description, {:data, {:eol, "CALL quantity"}}}
    stop_peer(description)

    {schema, ^port} = start_peer("schema", port)

    assert {:ok,
            {:mcp_catalogue_drift, %{revision: @version, changed: ["note", "quantity"]}} = drift} =
             Client.reconnect(client)

    assert {:ok, [%{name: "note", description: @reviewed}]} = Client.tools(client)
    assert {:error, ^drift} = Client.call_tool(client, "quantity", %{"value" => 7})
    assert {:error, ^drift} = quantity.call.(%{"value" => "7"})
    assert {:ok, "ok"} = note.call.(%{"text" => "ok"})
    assert_receive {^schema, {:data, {:eol, "CALL note"}}}
    refute_received {^schema, {:data, {:eol, "CALL quantity"}}}
    assert :ok = Client.close(client)
    stop_peer(schema)
  end

  defp options(port) do
    [
      transport: :streamable_http,
      url: "http://127.0.0.1:" <> port <> "/mcp",
      headers_provider: fn _ -> {:ok, %{"id" => "local", "version" => "1"}, []} end
    ]
  end

  defp start_peer(stage, port) do
    executable = System.find_executable("env") || raise("env was not found")

    args = [
      "-i",
      System.fetch_env!("MCP_TS_NODE"),
      System.fetch_env!("MCP_PINNED_PEER"),
      stage,
      port
    ]

    peer =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        {:line, 4096},
        {:args, args}
      ])

    assert_receive {^peer, {:data, {:eol, "READY " <> port}}}, 5_000
    {peer, port}
  end

  defp stop_peer(peer) do
    assert Port.command(peer, "stop\n")
    assert_receive {^peer, {:exit_status, 0}}, 5_000
  end
end
