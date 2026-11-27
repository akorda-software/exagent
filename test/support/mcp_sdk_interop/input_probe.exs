defmodule ExAgent.MCP.InputSDKProbe do
  use ExUnit.Case
  alias ExAgent.{Continuation, Store, Tool}
  alias ExAgent.MCP.{Client, Server}
  alias ExAgent.Message.Part.ToolReturn
  alias ExAgent.Test.{MCPHTTPServer, MCPInputFixture, MCPServerEndpoint}

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "sdk-loopback")}
  end

  test "C7 journals and reissues a round against the official TypeScript server", %{store: store} do
    assert run_round(peer_port(node_args(["server"])), store, "approved on SDK") ==
             "opaque +/ café\n=="
  end

  defp run_round(port, store, expected) do
    assert_receive {^port, {:data, {:eol, "READY " <> url}}}, 10_000
    binding = MCPInputFixture.binding()

    {:ok, client} =
      Client.start_link(
        transport: :streamable_http,
        url: url,
        continuation_binding: binding,
        headers_provider: fn _ -> {:ok, binding.principal, []} end
      )

    assert {:ok, [tool]} = Client.tools(client)
    agent = MCPInputFixture.agent(tool)
    opts = MCPInputFixture.options(store, :ephemeral, "sdk-client")

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)

    assert {:ok, [%{kind: :input, meta: %{"requestState" => state}} = item]} =
             Continuation.pending(store, "sdk-client")

    assert {:ok, %{continuation: ref}} =
             Continuation.supply_result(
               store,
               item,
               {:input, MCPInputFixture.accept("review", "approve", true)},
               MCPInputFixture.reviewer(tool)
             )

    assert {:ok, %{status: :succeeded, messages: messages}} = ExAgent.resume(agent, ref, opts)

    assert [%ToolReturn{status: :succeeded, content: ^expected}] =
             Enum.filter(ExAgent.Message.parts(messages), &match?(%ToolReturn{}, &1))

    assert :ok = Client.close(client)
    Port.command(port, "stop\n")
    assert_receive {^port, {:exit_status, 0}}, 5_000
    state
  end

  test "the official TypeScript client answers an ExAgent Plug across replicas", %{store: store} do
    peer = approval_peer(store)

    {output, status} =
      System.cmd(env(), node_args(["client", MCPHTTPServer.url(peer)]), stderr_to_stdout: true)

    assert status == 0, output
    assert_approval_calls(peer)
  end

  if System.get_env("MCP_ANUBIS_INSTALL_DIR") do
    test "C7 resumes with opaque state from an Anubis 2.2.0 server", %{store: store} do
      script = Path.join(__DIR__, "anubis_input_server.exs")
      elixir = System.find_executable("elixir")

      tooling =
        for key <- ~w(PATH LANG ERL_FLAGS MIX_HOME MIX_ARCHIVES MIX_REBAR3 HEX_HOME),
            value = System.get_env(key),
            do: key <> "=" <> value

      args =
        ["-i", "HEX_OFFLINE=1", "MIX_INSTALL_DIR=" <> System.fetch_env!("MCP_ANUBIS_INSTALL_DIR")] ++
          tooling ++ [elixir, script]

      assert is_binary(run_round(peer_port(args), store, "approved on Anubis"))
    end
  end

  defp peer_port(args) do
    Port.open({:spawn_executable, env()}, [
      :binary,
      :exit_status,
      :use_stdio,
      :stderr_to_stdout,
      {:line, 4096},
      {:args, args}
    ])
  end

  defp approval_peer(store) do
    parent = self()

    tool =
      Tool.new(
        name: "review",
        requires_approval: true,
        parameters_json_schema: %{
          type: "object",
          properties: %{value: %{type: "string"}},
          required: ["value"]
        },
        call: fn ctx, args ->
          send(parent, {:invoked, ctx.deps, args})
          "approved by SDK"
        end
      )

    options = [
      tools: [tool],
      mrtr_approval: [store: store, id: "sdk-approval", key: :crypto.strong_rand_bytes(32)]
    ]

    handlers =
      for id <- [:a, :b] do
        server = start_supervised!({Server, options}, id: id)
        MCPServerEndpoint.handler(server, protocol_version: "2026-07-28")
      end

    counter = :atomics.new(1, [])

    start_supervised!(
      {MCPHTTPServer,
       owner: self(),
       handler: fn request ->
         handler = Enum.at(handlers, rem(:atomics.add_get(counter, 1, 1), 2))
         handler.(request)
       end}
    )
  end

  defp assert_approval_calls(peer) do
    assert_receive {:invoked, "local", %{"value" => "review"}}
    refute_received {:invoked, _, _}

    assert [initial, followup] =
             for(
               %{json: %{"method" => "tools/call"} = call} <- MCPHTTPServer.journal(peer),
               do: call
             )

    assert initial["id"] !== followup["id"]

    assert followup["params"]["inputResponses"] ==
             MCPInputFixture.accept("approve", "approve", true)

    assert is_binary(followup["params"]["requestState"])
  end

  defp env, do: System.find_executable("env") || raise("env was not found")

  defp node_args(args),
    do: ["-i", System.fetch_env!("MCP_TS_NODE"), System.fetch_env!("MCP_INPUT_PEER") | args]
end
