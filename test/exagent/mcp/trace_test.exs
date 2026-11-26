defmodule ExAgent.MCP.TraceTest do
  use ExUnit.Case, async: false

  alias ExAgent.MCP.{Client, Modern, Server}
  alias ExAgent.Message.Part
  alias ExAgent.Observability.OpenTelemetry
  alias ExAgent.Test.{MCPHTTPServer, MCPServerEndpoint, MCPSpans}
  alias ExAgent.Tool

  @july "2026-07-28"
  @trace_id "4bf92f3577b34da6a3ce929d0e0e4736"
  @span_id "00f067aa0ba902b7"
  @parent "00-#{@trace_id}-#{@span_id}-01"
  @state "vendor=local-fixture"
  @actor %{"id" => "trusted", "version" => "1"}

  setup do
    MCPSpans.start!()
    owner = self()

    tool =
      Tool.new(
        name: "observe",
        call: fn ctx, args ->
          send(owner, {:tool_span, current(), :otel_baggage.get_all(), ctx.deps})

          if args["reject"] do
            {:tool_error, "synthetic-tool-error"}
          else
            "observed"
          end
        end
      )

    server = start_supervised!({Server, tools: [tool]})
    %{server: server}
  end

  for version <- ["2025-06-18", @july] do
    test "client, HTTP server and tool worker join the caller in MCP #{version}", %{
      server: server
    } do
      version = unquote(version)

      endpoint =
        MCPServerEndpoint.handler(server,
          protocol_version: version,
          trace: :trusted,
          authorize: &authenticate/1
        )

      peer = start_supervised!({MCPHTTPServer, owner: self(), handler: endpoint})

      {:ok, client} =
        Client.start_link(
          transport: :streamable_http,
          url: MCPHTTPServer.url(peer),
          headers_provider: fn _ -> {:ok, @actor, [{"authorization", "Bearer trusted"}]} end,
          protocol_version: version,
          trace: true
        )

      on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client, :normal) end)
      assert {:ok, [tool]} = Client.tools(client)

      {caller, observed} =
        MCPSpans.with_parent(
          fn caller ->
            assert {:ok, "observed"} = tool.call.(%{})
            assert current() == caller
            assert_receive {:tool_span, observed, baggage, "trusted"}
            assert baggage == %{}
            {caller, observed}
          end,
          [{"traceparent", @parent}, {"tracestate", @state}]
        )

      client_span = MCPSpans.await(:client, "tools/call observe")
      server_span = MCPSpans.await(:server, "tools/call observe")
      assert client_span.trace_id == from_hex(caller.otel_trace_id)
      assert client_span.parent == from_hex(caller.otel_span_id)
      assert server_span.trace_id == client_span.trace_id
      assert server_span.parent == client_span.id
      assert server_span.id == from_hex(observed.otel_span_id)
      assert server_span.tracestate == @state

      [call] = Enum.filter(MCPHTTPServer.journal(peer), &(&1.json["method"] == "tools/call"))
      meta = call.json["params"]["_meta"]
      assert meta["traceparent"] == "00-#{@trace_id}-#{hex(client_span.id, 16)}-01"
      assert meta["tracestate"] == @state
      refute Map.has_key?(meta, "baggage")
      refute Map.has_key?(call.headers, "traceparent")

      if version == @july do
        assert meta["io.modelcontextprotocol/protocolVersion"] == @july
        assert meta["io.modelcontextprotocol/clientCapabilities"] == %{}
      end

      for span <- [client_span, server_span] do
        assert span.attributes["mcp.method.name"] == "tools/call"
        assert span.attributes["mcp.protocol.version"] == version
        assert span.attributes["gen_ai.operation.name"] == "execute_tool"
        assert span.attributes["gen_ai.tool.name"] == "observe"
        assert span.attributes["jsonrpc.request.id"] == to_string(call.json["id"])
        refute inspect(span.attributes) =~ "Bearer"
        refute Map.has_key?(span.attributes, "mcp.session.id")
      end

      assert {:tool_error, "synthetic-tool-error"} = tool.call.(%{"reject" => true})

      for kind <- [:client, :server] do
        error = MCPSpans.await(kind, "tools/call observe")
        assert error.attributes["error.type"] == "tool_error"
        refute inspect(error) =~ "synthetic-tool-error"
      end

      assert :ok = Client.close(client)
    end
  end

  test "only an authenticated and trusted actor can select a validated remote parent", %{
    server: server
  } do
    owner = self()

    config =
      Server.Plug.init(
        server: server,
        protocol_version: @july,
        authorize: &authenticate/1,
        trace: fn actor ->
          send(owner, {:trace_policy, actor})
          actor == "trusted"
        end
      )

    request = %{
      "traceparent" => @parent,
      "tracestate" => @state,
      "baggage" => "credential=secret"
    }

    assert post(config, "expired", request).status == 401
    refute_received {:trace_policy, _}
    refute_received {:tool_span, _, _, _}
    refute_received {:mcp_span, _}

    MCPSpans.with_parent(fn local ->
      assert post(config, "trusted", %{
               request
               | "traceparent" => String.replace_suffix(@parent, "01", "03")
             }).status == 200

      assert_receive {:trace_policy, "trusted"}
      assert_receive {:tool_span, %{otel_trace_id: @trace_id}, %{}, "trusted"}
      accepted = MCPSpans.await(:server, "tools/call observe")
      assert accepted.parent == from_hex(@span_id)
      assert accepted.tracestate == @state
      refute accepted.links == []
      assert current() == local

      for {actor, parent} <- [
            {"other", @parent},
            {"trusted", %{"traceparent" => @parent}},
            {"trusted", "ff" <> binary_part(@parent, 2, 53)},
            {"trusted", "00-#{String.duplicate("0", 32)}-#{@span_id}-01"},
            {"trusted", @parent <> String.duplicate("x", 256)}
          ] do
        assert post(config, actor, %{request | "traceparent" => parent}).status == 200
        assert_receive {:trace_policy, ^actor}
        assert_receive {:tool_span, %{otel_trace_id: trace}, %{}, ^actor}
        assert trace == local.otel_trace_id
        rejected = MCPSpans.await(:server, "tools/call observe")
        assert rejected.parent == from_hex(local.otel_span_id)
        assert rejected.tracestate == ""
      end
    end)
  end

  test "the default Plug leaves peer context and baggage out of the worker", %{server: server} do
    options = [server: server, protocol_version: @july, authorize: &authenticate/1]
    meta = %{"traceparent" => @parent, "baggage" => "credential=secret"}

    assert post(Server.Plug.init(options), "trusted", meta).status == 200
    assert_receive {:tool_span, :undefined, %{}, "trusted"}
    refute_received {:mcp_span, _}

    assert post(Server.Plug.init([trace: :local] ++ options), "trusted", meta).status == 200
    assert_receive {:tool_span, %{otel_trace_id: local}, %{}, "trusted"}
    refute local == @trace_id
    assert %{links: []} = MCPSpans.await(:server, "tools/call observe")
  end

  test "an agent's tool span parents the MCP call without exposing credential headers", %{
    server: server
  } do
    endpoint =
      MCPServerEndpoint.handler(server,
        protocol_version: @july,
        trace: :trusted,
        authorize: &authenticate/1
      )

    peer = start_supervised!({MCPHTTPServer, owner: self(), handler: endpoint})

    {:ok, client} =
      Client.start_link(
        transport: :streamable_http,
        url: MCPHTTPServer.url(peer),
        headers_provider: fn _ -> {:ok, @actor, [{"authorization", "Bearer trusted"}]} end,
        protocol_version: @july,
        trace: true
      )

    assert {:ok, [tool]} = Client.tools(client)
    call = %Part.ToolCall{tool_name: "observe", tool_call_id: "fixture", args: %{}}

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]},
        tools: [tool],
        observability: OpenTelemetry.new()
      )

    telemetry = {__MODULE__, make_ref()}
    event = [:exagent, :tool, :stop]
    :ok = :telemetry.attach(telemetry, event, &__MODULE__.report_tool/4, self())
    on_exit(fn -> :telemetry.detach(telemetry) end)

    events = agent |> ExAgent.run_stream("call the tool") |> Enum.to_list()

    assert [{:tool_call_finished, %{call_ref: call_ref}}] =
             Enum.filter(events, &match?({:tool_call_finished, _}, &1))

    assert {:result, %{output: "done"}} = List.last(events)
    refute inspect(events, limit: :infinity) =~ "Bearer trusted"
    assert_receive {:tool_telemetry, measurements, %{call_ref: ^call_ref} = metadata}
    refute inspect({measurements, metadata}) =~ "Bearer trusted"

    local = MCPSpans.await(:internal, "execute_tool observe")
    outgoing = MCPSpans.await(:client, "tools/call observe")
    incoming = MCPSpans.await(:server, "tools/call observe")
    assert local.attributes["exagent.call_ref"] == call_ref
    assert outgoing.parent == local.id
    assert incoming.parent == outgoing.id
    assert incoming.trace_id == local.trace_id and outgoing.trace_id == local.trace_id
    assert :ok = Client.close(client)
  end

  def report_tool(_, measurements, metadata, owner),
    do: send(owner, {:tool_telemetry, measurements, metadata})

  test "Finch telemetry receives the serialized carrier without the host tracing context", %{
    server: server
  } do
    endpoint =
      MCPServerEndpoint.handler(server, protocol_version: @july, authorize: &authenticate/1)

    peer = start_supervised!({MCPHTTPServer, owner: self(), handler: endpoint})
    pool = __MODULE__.Pool
    start_supervised!({Finch, name: pool, pools: %{default: [protocols: [:http1]]}})
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:finch, :request, :stop],
        &__MODULE__.report_finch/4,
        {pool, self()}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    MCPSpans.with_parent(fn _ ->
      {:ok, client} =
        Client.start_link(
          transport: :streamable_http,
          url: MCPHTTPServer.url(peer),
          finch: pool,
          headers: [{"authorization", "Bearer trusted"}],
          protocol_version: @july,
          trace: true
        )

      [discover] = MCPHTTPServer.journal(peer)
      assert is_binary(discover.json["params"]["_meta"]["traceparent"])
      assert_receive {:finch_trace, transport_config}
      refute Map.has_key?(transport_config, :trace)
      assert :ok = Client.close(client)
    end)
  end

  def report_finch(_, _, %{name: pool, result: {:ok, %{config: config}}}, {pool, owner}),
    do: send(owner, {:finch_trace, config})

  def report_finch(_, _, _, _), do: :ok

  test "stdio requests take a fresh context from the caller" do
    owner = self()
    ref = make_ref()

    send_stdio = fn ^ref, bytes ->
      request = Jason.decode!(bytes)

      result =
        case request["method"] do
          "initialize" -> ExAgent.Test.MCPInitialize.result()
          "tools/call" -> %{"content" => [%{"type" => "text", "text" => "ok"}]}
          _ -> nil
        end

      if result do
        send(owner, {:wire, request})
        reply = %{"jsonrpc" => "2.0", "id" => request["id"], "result" => result}
        send(self(), {ref, {:data, Jason.encode!(reply) <> "\n"}})
      end

      :ok
    end

    {:ok, client} = Client.start_link(transport: {send_stdio, ref}, trace: true)

    for _ <- 1..2 do
      MCPSpans.with_parent(fn caller ->
        assert {:ok, "ok"} = Client.call_tool(client, "echo", %{})
        assert_receive {:wire, %{"method" => "tools/call", "params" => %{"_meta" => meta}}}
        op = MCPSpans.await(:client, "tools/call echo")
        assert op.parent == from_hex(caller.otel_span_id)
        assert meta == %{"traceparent" => "00-#{caller.otel_trace_id}-#{hex(op.id, 16)}-01"}
      end)
    end

    assert :ok = Client.close(client)
  end

  for profile <- [:stdio, "2025-06-18", @july] do
    test "records bounded client schema diagnostics over #{profile}" do
      {:ok, client} = schema_client(unquote(profile))
      assert {:ok, [tool]} = Client.tools(client)
      notice = Tool.Result.schema_error()

      for {variant, diagnostic} <- [
            {"mismatch", "schema_mismatch"},
            {"missing", "missing_structured_content"},
            {"non_object", "invalid_structured_content"}
          ] do
        assert {:tool_error, ^notice} =
                 tool.call.(%{"variant" => variant, "arg" => "private arg"})

        span = MCPSpans.await(:client, "tools/call validate")
        assert span.attributes["error.type"] == "tool_result_schema_mismatch"
        assert span.attributes["mcp.tool.result_schema.reason"] == diagnostic
        assert span.attributes["jsonrpc.request.id"] =~ ~r/^\d+$/
        assert span.status == {:status, :error, ""}
        refute inspect(span) =~ "private"
      end

      assert :ok = Client.close(client)
    end
  end

  defp schema_client(:stdio) do
    ref = make_ref()

    send_stdio = fn ^ref, bytes ->
      case Jason.decode!(bytes) do
        %{"method" => method, "id" => id, "params" => params} ->
          reply = %{"jsonrpc" => "2.0", "id" => id, "result" => schema_fixture(method, params)}
          send(self(), {ref, {:data, Jason.encode!(reply) <> "\n"}})

        _ ->
          :ok
      end
    end

    Client.start_link(transport: {send_stdio, ref}, trace: true)
  end

  defp schema_client(version) do
    handler = fn
      %{json: %{"method" => "initialize", "id" => id}} ->
        MCPHTTPServer.initialize(id)

      %{json: %{"method" => method, "id" => id, "params" => params}} ->
        result = schema_fixture(method, params)
        MCPHTTPServer.json(id, if(version == @july, do: Modern.result(result), else: result))

      %{method: "DELETE"} ->
        {204, [], ""}

      request ->
        MCPHTTPServer.normal(request)
    end

    peer = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})

    Client.start_link(
      transport: :streamable_http,
      url: MCPHTTPServer.url(peer),
      headers_provider: fn _ -> {:ok, @actor, []} end,
      protocol_version: version,
      trace: true
    )
  end

  defp schema_fixture("initialize", _), do: ExAgent.Test.MCPInitialize.result()

  defp schema_fixture("server/discover", _),
    do: %{"supportedVersions" => [@july], "capabilities" => %{"tools" => %{}}}

  defp schema_fixture("tools/list", _) do
    output = %{
      "type" => "object",
      "required" => ["private property"],
      "properties" => %{"private property" => %{"type" => "integer"}}
    }

    %{"tools" => [%{"name" => "validate", "inputSchema" => %{}, "outputSchema" => output}]}
  end

  defp schema_fixture("tools/call", %{"arguments" => %{"variant" => variant}}) do
    result = %{"content" => [%{"type" => "text", "text" => "private fallback"}]}

    case variant do
      "missing" -> result
      "non_object" -> Map.put(result, "structuredContent", "private scalar")
      "mismatch" -> Map.put(result, "structuredContent", %{"private property" => "private value"})
    end
  end

  defp current do
    case :otel_tracer.current_span_ctx() do
      :undefined -> :undefined
      span -> :otel_span.hex_span_ctx(span)
    end
  end

  defp authenticate(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> actor] when actor in ["trusted", "other"] -> {:ok, actor}
      _ -> {:error, :invalid}
    end
  end

  defp post(config, actor, meta) do
    params = Modern.request_params(%{"name" => "observe"})
    params = update_in(params["_meta"], &Map.merge(&1, meta))

    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => "peer-id",
        "method" => "tools/call",
        "params" => params
      })

    Plug.Test.conn("POST", "/mcp", body)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("accept", "application/json, text/event-stream")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> actor)
    |> Plug.Conn.put_req_header("mcp-protocol-version", @july)
    |> Plug.Conn.put_req_header("mcp-method", "tools/call")
    |> Plug.Conn.put_req_header("mcp-name", "observe")
    |> Server.Plug.call(config)
  end

  defp from_hex(value), do: String.to_integer(value, 16)

  defp hex(value, size),
    do: value |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(size, "0")
end
