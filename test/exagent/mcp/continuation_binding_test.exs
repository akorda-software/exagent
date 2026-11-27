defmodule ExAgent.MCP.ContinuationBindingTest do
  use ExUnit.Case, async: false
  alias ExAgent.Continuation.{Approval, Frame, Record}
  alias ExAgent.MCP.{Client, Modern, Server}
  alias ExAgent.Test.MCPServerEndpoint
  alias ExAgent.Test.MCPHTTPServer, as: HTTPServer
  alias ExAgent.{Catalog, Continuation, Permissions, Run, Store}
  alias ExAgent.Message.{Part, Request}

  @malformed_stdio_error "synthetic unshaped diagnostic"
  @stdio_rejection %{
    "code" => -32602,
    "message" => "synthetic rpc message",
    "data" => %{"diagnostic" => "synthetic rpc data"},
    "detail" => "synthetic rpc extra field"
  }
  @output_schema %{
    "type" => "object",
    "properties" => %{"receipt" => %{"type" => "string"}},
    "required" => ["receipt"]
  }

  setup do
    first = start_supervised!({HTTPServer, owner: self()})
    second = start_supervised!({HTTPServer, owner: self()}, id: :second)

    start_supervised!(
      {Finch, name: __MODULE__.Pool, pools: %{default: [protocols: [:http1], size: 4]}}
    )

    start_supervised!({Store.ETS, name: __MODULE__})
    %{first: first, second: second, store: Store.scoped({Store.ETS, __MODULE__}, "mcp-binding")}
  end

  defp identity(principal \\ "account-one"),
    do: %{
      endpoint: %{"id" => "synthetic-service", "version" => "1"},
      principal: %{"id" => principal, "version" => "1"}
    }

  defp tool(remote, identity \\ identity(), credentials \\ "first-secret", opts \\ []) do
    {:ok, client} =
      Client.start_link(
        [
          transport: :streamable_http,
          url: HTTPServer.url(remote),
          finch: __MODULE__.Pool,
          timeout: 2_000,
          headers: [{"authorization", "Bearer " <> credentials}],
          continuation_binding: identity
        ] ++ Keyword.put_new(opts, :protocol_version, "2025-06-18")
      )

    Process.unlink(client)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client, :normal) end)
    {:ok, [tool]} = Client.tools(client)
    {client, tool}
  end

  defp rotating_tool(remote, version \\ "2025-06-18") do
    binding = identity()
    credentials = start_supervised!({Agent, fn -> {binding.principal, "synthetic-initial"} end})

    {:ok, client} =
      Client.start_link(
        transport: :streamable_http,
        url: HTTPServer.url(remote),
        protocol_version: version,
        continuation_binding: binding,
        headers_provider: fn %{principal: expected} ->
          ^expected = binding.principal

          case Agent.get(credentials, & &1) do
            {:error, _} = error -> error
            {principal, token} -> {:ok, principal, [{"authorization", "Bearer " <> token}]}
          end
        end
      )

    Process.unlink(client)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client, :normal) end)
    {:ok, [tool]} = Client.tools(client)
    {client, tool, credentials}
  end

  defp agent(tool) do
    owner = self()

    model = %ExAgent.Models.Test{
      script: [
        fn ->
          send(owner, :model_first)

          {:tool_calls,
           [
             %Part.ToolCall{
               tool_name: tool.name,
               tool_call_id: "one",
               args: %{"text" => "effect"}
             }
           ]}
        end,
        fn ->
          send(owner, :model_second)
          "done"
        end
      ]
    }

    ExAgent.new(model: model, tools: [tool])
  end

  defp opts(store),
    do: [
      permissions: Permissions.new!(default: :ask),
      continuation: %{
        store: store,
        id: "conversation",
        durability: :ephemeral,
        expires_at: nil,
        deadline_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: 30_000,
        definition: %{"id" => "mcp-agent", "version" => "1"},
        policy: %{"id" => "policy", "version" => "1"},
        model_ref: %{"id" => "test-model", "version" => "1"},
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]

  defp approve(store, paused) do
    id = paused.continuation.id

    {:ok, %{status: :pending, record: record}} =
      Continuation.get(store, id, diagnostics: true)

    [{approval_id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    {:ok, %{record: approved}} =
      ExAgent.Test.Review.decide(store, id, :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approve",
        approval_id: approval_id,
        payload_hash: approval["payload_hash"],
        actor: :trusted,
        authorize: fn :trusted, :approve, _ -> {:ok, "human"} end
      )

    %{paused.continuation | revision: approved["revision"]}
  end

  defp effects(remote),
    do: Enum.filter(HTTPServer.journal(remote), &match?(%{json: %{"method" => "tools/call"}}, &1))

  defp advertise_output(remote, schema, respond) do
    HTTPServer.handler(remote, fn
      %{json: %{"method" => "tools/list", "id" => id}} = request ->
        {200, _, bytes} = HTTPServer.normal(request)
        [tool] = Jason.decode!(bytes)["result"]["tools"]
        HTTPServer.json(id, %{"tools" => [Map.put(tool, "outputSchema", schema)]})

      %{json: %{"method" => "tools/call"}} = request ->
        respond.(request)

      request ->
        HTTPServer.normal(request)
    end)
  end

  defp structured_receipt(%{json: %{"id" => id}}) do
    HTTPServer.json(id, %{
      "content" => [%{"type" => "text", "text" => "historical receipt"}],
      "structuredContent" => %{"receipt" => 42}
    })
  end

  defp advertise_description(peer, description) do
    HTTPServer.handler(peer, fn
      %{json: %{"method" => "server/discover", "id" => id}} ->
        HTTPServer.json(
          id,
          Modern.result(%{"supportedVersions" => [Modern.version()], "capabilities" => %{}})
        )

      %{json: %{"method" => "tools/list", "id" => id}} = request ->
        {200, _, bytes} = HTTPServer.normal(request)
        [spec] = Jason.decode!(bytes)["result"]["tools"]
        result = %{"tools" => [Map.put(spec, "description", description)]}

        result =
          if request.headers["mcp-protocol-version"] == Modern.version(),
            do: Modern.result(result),
            else: result

        HTTPServer.json(id, result)

      request ->
        HTTPServer.normal(request)
    end)
  end

  defp definition_fingerprint(tool, run_opts) do
    options = Map.take(run_opts[:continuation], [:policy, :model_ref, :model_codec])

    {:ok, reference} =
      Catalog.fingerprint([agent: agent(tool), id: "mcp-agent"] ++ Map.to_list(options))

    reference
  end

  test "the live MCP revision and description change the definition and block an open approval",
       ctx do
    config = opts(ctx.store)

    advertise_description(ctx.first, "Echo the reviewed text")
    {_, original} = tool(ctx.first)
    {_, modern} = tool(ctx.first, identity(), "first-secret", protocol_version: Modern.version())

    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(original), "go", config)

    advertise_description(ctx.first, "Echo the requested text")
    {_, edited} = tool(ctx.first)

    assert [original, modern, edited]
           |> Enum.map(&definition_fingerprint(&1, config))
           |> Enum.uniq()
           |> length() == 3

    assert {:ok, [_]} = Continuation.pending(ctx.store, paused.continuation.id)

    reference = approve(ctx.store, paused)

    for changed <- [modern, edited] do
      assert {:error, %{reason: :continuation_tools_changed}} =
               ExAgent.resume(agent(changed), reference, config)
    end

    assert effects(ctx.first) == []
    refute_received :model_second
  end

  for backend <- [:ets, :postgres] do
    if backend == :postgres, do: @tag(:postgres)

    test "the locked definition resumes an open approval after description drift in #{backend}",
         ctx do
      {store, durability} = catalogue_store(ctx, unquote(backend))
      config = put_in(opts(store), [:continuation, :durability], durability)
      advertise_description(ctx.first, "Reviewed text")
      {live, original} = tool(ctx.first)
      assert {:ok, bytes} = Client.snapshot(live)
      assert :ok = Client.close(live)

      ref = definition_fingerprint(original, config)
      config = put_in(config, [:continuation, :definition], ref)
      assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(original), "go", config)
      assert_received :model_first

      advertise_description(ctx.first, "Changed by the peer")
      before = HTTPServer.journal(ctx.first)

      {pinned, restored} =
        tool(ctx.first, identity(), "first-secret", pinned: bytes, on_drift: :serve_pinned)

      assert HTTPServer.journal(ctx.first) == before
      assert definition_fingerprint(restored, config) == ref

      assert {:ok, {:mcp_catalogue_drift, %{added: [], removed: [], changed: ["echo"]}}} =
               Client.reconnect(pinned)

      assert {:ok, [tool]} = Client.tools(pinned)
      assert tool.description == "Reviewed text"
      assert definition_fingerprint(tool, config) == ref

      assert {:ok, %{status: :succeeded, output: "done", tool_calls: 1}} =
               ExAgent.resume(agent(tool), approve(store, paused), config)

      assert_received :model_second
      assert length(effects(ctx.first)) == 1
    end

    if backend == :postgres, do: @tag(:postgres)

    test "a warm routing catalogue cannot hide MCP schema drift from C7 in #{backend}", ctx do
      advertise = fn type ->
        HTTPServer.handler(ctx.first, fn %{json: %{"id" => id, "method" => method}} ->
          result =
            case method do
              "server/discover" ->
                %{"supportedVersions" => [Modern.version()], "capabilities" => %{}}

              "tools/list" ->
                %{
                  "ttlMs" => 60_000,
                  "cacheScope" => "private",
                  "tools" => [
                    %{
                      "name" => "echo",
                      "inputSchema" => %{
                        "type" => "object",
                        "properties" => %{"text" => %{"type" => type}}
                      }
                    }
                  ]
                }

              "tools/call" ->
                %{"content" => [%{"type" => "text", "text" => "effect"}]}
            end

          HTTPServer.json(id, Modern.result(result))
        end)
      end

      advertise.("string")

      {client, original} =
        tool(ctx.first, identity(), "first-secret", protocol_version: Modern.version())

      assert {:ok, "effect"} = Client.call_tool(client, "echo", %{"text" => "warm"})
      assert {:ok, "effect"} = Client.call_tool(client, "echo", %{"text" => "warm again"})
      {store, durability} = catalogue_store(ctx, unquote(backend))
      config = put_in(opts(store), [:continuation, :durability], durability)
      assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(original), "go", config)
      reference = approve(store, paused)

      advertise.("integer")
      assert {:ok, [changed]} = Client.tools(client)
      refute Frame.fingerprint(changed) == Frame.fingerprint(original)

      assert {:error, %{reason: :continuation_tools_changed}} =
               ExAgent.resume(agent(changed), reference, config)

      assert length(effects(ctx.first)) == 2

      lists = Enum.count(HTTPServer.journal(ctx.first), &(&1.json["method"] == "tools/list"))
      assert lists == 3
      refute_received :model_second
    end
  end

  test "review binds both the final name and the original remote identity", ctx do
    alias ExAgent.Toolset

    discover = fn name ->
      HTTPServer.handler(ctx.first, fn
        %{json: %{"method" => "tools/list", "id" => id}} ->
          HTTPServer.json(id, %{
            "tools" => [
              %{"name" => name, "description" => "Lookup", "inputSchema" => %{"type" => "object"}}
            ]
          })

        request ->
          HTTPServer.normal(request)
      end)

      {_, remote} = tool(ctx.first)

      [local] =
        [remote]
        |> Toolset.require_approval()
        |> Toolset.rename(%{name => "search"})
        |> Toolset.prefix("gh_")

      local
    end

    original = discover.("search")
    opts = Keyword.delete(opts(ctx.store), :permissions)
    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(original), "go", opts)

    assert {:ok, [%Continuation.ApprovalRequest{tool_name: "gh_search"}]} =
             Continuation.pending(ctx.store, "conversation")

    reference = approve(ctx.store, paused)

    for changed <- [discover.("lookup"), %{original | requires_approval: false}] do
      assert {:error, %{reason: :continuation_tools_changed}} =
               ExAgent.resume(agent(changed), reference, opts)

      assert effects(ctx.first) == []
    end

    assert {:ok, %{output: "done"}} = ExAgent.resume(agent(discover.("search")), reference, opts)
    assert [%{json: %{"params" => %{"name" => "search"}}}] = effects(ctx.first)
  end

  test "a durable HTTP tool uses the final result after informational responses", ctx do
    {_, tool} = tool(ctx.first)

    HTTPServer.handler(ctx.first, fn
      %{json: %{"method" => "tools/call"}} = request ->
        hints = [{"mcp-session-id", "provisional"}, {"content-type", "text/plain"}]
        {:informational, [{100, []}, {103, hints}], HTTPServer.normal(request)}

      request ->
        HTTPServer.normal(request)
    end)

    assert {:ok, %{output: "done", status: :succeeded, request_count: 2} = result} =
             ExAgent.run(agent(tool), "go", Keyword.delete(opts(ctx.store), :permissions))

    assert_tool_outcome(ctx.store, result, :succeeded, :completed)
    assert length(effects(ctx.first)) == 1
    assert_received :model_second
  end

  test "a durable HTTP isError reply is a confirmed tool error and the run continues", ctx do
    {_, tool} = tool(ctx.first)

    HTTPServer.handler(ctx.first, fn
      %{json: %{"method" => "tools/call", "id" => id}} ->
        HTTPServer.json(id, %{
          "isError" => true,
          "content" => [%{"type" => "text", "text" => "remote rejection"}]
        })

      request ->
        HTTPServer.normal(request)
    end)

    assert {:ok, %{output: "done", status: :succeeded, request_count: 2} = result} =
             ExAgent.run(agent(tool), "go", Keyword.delete(opts(ctx.store), :permissions))

    assert_tool_outcome(ctx.store, result, :tool_error, :completed)
    assert_received :model_second

    assert [%Part.ToolReturn{content: "remote rejection"}] =
             for(
               %Request{parts: parts} <- result.messages,
               %Part.ToolReturn{} = p <- parts,
               do: p
             )

    assert ExAgent.Message.from_json(ExAgent.Message.to_json(result.messages)) ==
             {:ok, result.messages}

    assert length(effects(ctx.first)) == 1
  end

  test "an HTTP tool timeout leaves a durable effect for reconciliation", ctx do
    advertise_output(ctx.first, @output_schema, fn _ -> :hold end)
    {_, tool} = tool(ctx.first)
    assert tool.result_schema == @output_schema

    assert {:error, %ExAgent.RunError{reason: {:tool_execution_failed, "echo", :timeout}}} =
             ExAgent.run(agent(tool), "go", Keyword.delete(opts(ctx.store), :permissions))

    assert {:ok, %{status: :uncertain, record: record}} =
             Continuation.get(ctx.store, "conversation", diagnostics: true)

    assert [%{"state" => "confirmed", "outcome" => %{"status" => "unknown"}}] =
             for({_, e} <- record["execution"]["effects"], e["intent"]["kind"] == "tool", do: e)

    assert length(effects(ctx.first)) == 1
    refute_received :model_second
  end

  test "a new approval binds the MCP result schema and a mismatch confirms one effect", ctx do
    advertise_output(ctx.first, @output_schema, &structured_receipt/1)
    {_, original} = tool(ctx.first)
    assert original.result_schema == @output_schema
    config = opts(ctx.store)

    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(original), "go", config)
    ref = approve(ctx.store, paused)

    changed_schema = put_in(@output_schema, ["properties", "receipt", "type"], "integer")
    advertise_output(ctx.first, changed_schema, &structured_receipt/1)
    {_, changed} = tool(ctx.first)

    # A host can still impose a common output schema after result hooks. The
    # executable remote contract varies independently and must remain bound.
    public_schema = %{"type" => "object"}
    assert {:ok, enforced} = Frame.fingerprint(%{original | result_schema: public_schema})
    assert {:ok, altered} = Frame.fingerprint(%{changed | result_schema: public_schema})
    refute enforced == altered

    assert {:error, %ExAgent.RunError{reason: :continuation_tools_changed}} =
             ExAgent.resume(agent(changed), ref, config)

    assert effects(ctx.first) == []
    refute_received :model_second

    assert {:ok, %{output: "done"} = result} = ExAgent.resume(agent(original), ref, config)
    record = assert_tool_outcome(ctx.store, result, :tool_error, :completed)
    assert length(effects(ctx.first)) == 1

    effect =
      Enum.find(Map.values(record["execution"]["effects"]), &(&1["intent"]["kind"] == "tool"))

    assert effect["intent"]["payload"]["result_schema"] == @output_schema
    notice = ExAgent.Tool.Result.schema_error()

    assert [%Part.ToolReturn{content: ^notice}] =
             for(
               %Request{parts: parts} <- result.messages,
               %Part.ToolReturn{} = p <- parts,
               do: p
             )
  end

  for version <- [:nil_schema, :absent_schema] do
    @version version
    test "an older approval preserves text with #{@version} in its MCP fingerprint", ctx do
      {_, previous} = tool(ctx.first)
      config = opts(ctx.store)
      assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(previous), "go", config)

      if @version == :absent_schema, do: omit_schema_from_record(ctx.store, previous)

      advertise_output(ctx.first, @output_schema, &structured_receipt/1)
      {_, current} = tool(ctx.first)
      assert current.result_schema == @output_schema

      ref = approve(ctx.store, paused)
      assert {:ok, %{output: "done"} = result} = ExAgent.resume(agent(current), ref, config)
      record = assert_tool_outcome(ctx.store, result, :succeeded, :completed)
      assert length(effects(ctx.first)) == 1

      assert [%Part.ToolReturn{content: "historical receipt"}] =
               for(
                 %Request{parts: parts} <- result.messages,
                 %Part.ToolReturn{} = p <- parts,
                 do: p
               )

      effect =
        Enum.find(Map.values(record["execution"]["effects"]), &(&1["intent"]["kind"] == "tool"))

      refute Map.has_key?(effect["intent"]["payload"], "result_schema")
    end
  end

  defp omit_schema_from_record(store, tool) do
    id = "conversation"
    {:ok, descriptor} = Frame.fingerprint_data(tool)
    {:ok, hash} = Record.digest(Map.drop(descriptor, ~w(result_schema effect)))
    {:ok, record} = Store.load_record(store, :agent, id)

    record =
      record
      |> put_in(["execution", "progress", "runtime", "selected_tools", tool.name], hash)
      |> update_in(["execution", "effects"], fn effects ->
        Map.new(effects, fn {id, effect} ->
          {id, put_in(effect, ["intent", "payload", "request_data", "tools", tool.name], hash)}
        end)
      end)
      |> update_in(["execution", "progress", "approvals"], fn approvals ->
        Map.new(approvals, fn {id, approval} ->
          {:ok, legacy} =
            approval
            |> Map.drop(["decision", "payload_hash"])
            |> Map.put("schema_hash", hash)
            |> Approval.new()

          {id, legacy}
        end)
      end)

    key = {store.namespace, :agent, id}
    {:ok, bytes} = Record.encode(record, key)
    {:ok, physical} = Record.key(key)
    :ets.insert(__MODULE__, {physical, bytes})
  end

  test "a concurrent call's session 404 leaves an already sent tool effect uncertain", ctx do
    assert_session_invalidation(ctx, :concurrent_call)
  end

  test "the session 404 of a ping reply leaves the tool effect uncertain", ctx do
    assert_session_invalidation(ctx, :ping_ack)
  end

  defp assert_session_invalidation(ctx, source) do
    {client, tool} = tool(ctx.first)
    owner = self()
    ping = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "ping", "id" => "server-ping"})

    HTTPServer.handler(ctx.first, fn
      %{json: %{"method" => "tools/call", "params" => %{"arguments" => %{"text" => "effect"}}}} ->
        send(owner, :effect_recorded)
        if source == :ping_ack, do: {:stream, ["data: " <> ping <> "\n\n"], :hold}, else: :hold

      %{json: %{"method" => "tools/call", "params" => %{"arguments" => %{"text" => "expired"}}}} ->
        {404, [], ""}

      %{json: %{"id" => "server-ping", "result" => %{}}} ->
        {404, [], ""}

      request ->
        HTTPServer.normal(request)
    end)

    agent = agent(tool)
    run_opts = Keyword.delete(opts(ctx.store), :permissions)
    run = Task.async(fn -> ExAgent.run(agent, "go", run_opts) end)
    assert_receive :effect_recorded, 2_000

    if source == :concurrent_call do
      assert {:error, :session_expired} =
               Client.call_tool(client, "echo", %{"text" => "expired"})
    else
      assert_receive {:mcp_request, _, _, %{json: %{"id" => "server-ping", "result" => %{}}}},
                     2_000
    end

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "echo", :session_invalidated},
              partial: partial
            }} = Task.await(run)

    assert_tool_outcome(ctx.store, partial, :unknown, :uncertain)

    assert {:error, :not_ready} = Client.tools(client)
    assert :ok = Client.reconnect(client)
    assert length(effects(ctx.first)) == if(source == :concurrent_call, do: 2, else: 1)
    refute_received :effect_recorded
    refute_received :model_second
  end

  test "connection refusal before the tool body leaves a confirmed failure", ctx do
    {client, tool} = tool(ctx.first)
    assert effects(ctx.first) == []
    assert :ok = stop_supervised(HTTPServer)

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "echo", :http_transport_error},
              partial: partial
            }} = ExAgent.run(agent(tool), "go", Keyword.delete(opts(ctx.store), :permissions))

    assert_tool_outcome(ctx.store, partial, :failed, :failed)
    assert partial.request_count == 1
    refute_received :model_second
    assert {:error, :http_transport_error} = Client.call_tool(client, "echo", %{})
  end

  for {source, reason, outcome, record_status} <- [
        {:disconnect_before_status, :http_transport_error, :unknown, :uncertain},
        {202, {:http_status, 202}, :unknown, :uncertain},
        {204, {:http_status, 204}, :unknown, :uncertain},
        {500, {:http_status, 500}, :unknown, :uncertain},
        {502, {:http_status, 502}, :unknown, :uncertain},
        {503, {:http_status, 503}, :unknown, :uncertain},
        {504, {:http_status, 504}, :unknown, :uncertain},
        {520, {:http_status, 520}, :unknown, :uncertain},
        {524, {:http_status, 524}, :unknown, :uncertain},
        {598, {:http_status, 598}, :unknown, :uncertain},
        {501, {:http_status, 501}, :failed, :failed},
        {522, {:http_status, 522}, :failed, :failed},
        {:malformed_json, :invalid_jsonrpc, :unknown, :uncertain},
        {:forbidden_ack, :forbidden, :unknown, :uncertain},
        {:disconnected_sse, :http_transport_error, :unknown, :uncertain},
        {:http_worker_down, :http_worker_down, :unknown, :uncertain},
        {:malformed_result_block, :invalid_tool_result, :unknown, :uncertain},
        {:malformed_structured_content, :invalid_tool_result, :unknown, :uncertain},
        {:rpc_error, {:jsonrpc_error, -32602}, :failed, :failed},
        {:forbidden_call, :forbidden, :failed, :failed}
      ] do
    test "durable HTTP tool outcome after #{source}", ctx do
      assert_http_outcome(
        ctx,
        unquote(source),
        unquote(reason),
        unquote(outcome),
        unquote(record_status)
      )
    end
  end

  defp assert_http_outcome(ctx, source, reason, outcome, record_status) do
    {client, tool} = tool(ctx.first)
    owner = self()
    effect_expected? = source not in [:forbidden_call, 501, 522]
    ping = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "ping", "id" => "server-ping"})
    json_headers = [{"content-type", "application/json"}]

    HTTPServer.handler(ctx.first, fn
      %{json: %{"method" => "tools/call", "id" => id}} ->
        if effect_expected?, do: send(owner, :effect_recorded)

        case source do
          :disconnect_before_status ->
            :disconnect

          status when is_integer(status) ->
            {status, [], ""}

          :malformed_json ->
            {200, json_headers, "{"}

          :forbidden_call ->
            {403, [], ""}

          :malformed_result_block ->
            HTTPServer.json(id, %{"content" => [%{"type" => "image"}]})

          :malformed_structured_content ->
            HTTPServer.json(id, %{"content" => [], "structuredContent" => [1]})

          :tool_error ->
            HTTPServer.json(id, %{
              "isError" => true,
              "content" => [%{"type" => "text", "text" => "remote rejection"}]
            })

          :rpc_error ->
            body =
              Jason.encode!(%{
                "jsonrpc" => "2.0",
                "id" => id,
                "error" => %{"code" => -32602, "message" => "declined"}
              })

            {200, json_headers, body}

          _ ->
            {:stream, ["data: " <> ping <> "\n\n"], :hold}
        end

      %{json: %{"id" => "server-ping", "result" => %{}}} ->
        if source == :forbidden_ack, do: {403, [], ""}, else: {202, [], ""}

      request ->
        HTTPServer.normal(request)
    end)

    agent = agent(tool)
    run_opts = Keyword.delete(opts(ctx.store), :permissions)
    run = Task.async(fn -> ExAgent.run(agent, "go", run_opts) end)

    if source in [:disconnected_sse, :http_worker_down] do
      assert_receive {:mcp_request, _, socket_worker,
                      %{json: %{"method" => "tools/call", "id" => id}}},
                     2_000

      assert_receive {:mcp_request, _, _, %{json: %{"id" => "server-ping", "result" => %{}}}},
                     2_000

      case source do
        :disconnected_sse ->
          HTTPServer.release(socket_worker, :disconnect)

        :http_worker_down ->
          %{worker: request_worker} = :sys.get_state(client).pending[id]
          Process.exit(request_worker, :kill)
      end
    end

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "echo", ^reason},
              partial: partial
            }} = Task.await(run)

    assert_tool_outcome(ctx.store, partial, outcome, record_status)
    assert partial.request_count == 1
    assert {:ok, [_]} = Client.tools(client)
    assert [%{body: body, headers: headers}] = effects(ctx.first)
    assert headers["content-length"] == Integer.to_string(byte_size(body))
    refute Map.has_key?(headers, "transfer-encoding")
    if effect_expected?, do: assert_received(:effect_recorded)
    refute_received :effect_recorded
    refute_received :model_second

    if source == :malformed_json do
      assert {:error, {:result_unconfirmed, :invalid_jsonrpc}} =
               Client.call_tool(client, "echo", %{"text" => "direct"})
    end
  end

  defp assert_tool_outcome(store, partial, outcome, record_status) do
    assert [^outcome] =
             for(
               %Request{parts: parts} <- partial.messages,
               %Part.ToolReturn{tool_call_id: "one", status: status} <- parts,
               do: status
             )

    assert {:ok, %{status: ^record_status, record: record}} =
             Continuation.get(store, "conversation", diagnostics: true)

    encoded_outcome = Atom.to_string(outcome)

    assert [%{"state" => "confirmed", "outcome" => %{"status" => ^encoded_outcome}}] =
             for(
               {_, effect} <- record["execution"]["effects"],
               effect["intent"]["kind"] == "tool",
               do: effect
             )

    record
  end

  for backend <- [:ets, :postgres], version <- ["2025-06-18", "2026-07-28"] do
    if backend == :postgres, do: @tag(:postgres)

    test "MCP #{version} revocation after approval confirms a rejection in #{backend}", ctx do
      fixture = catalogue_approval(ctx, unquote(backend), unquote(version))
      rotate_catalogue_credentials(fixture, :revoked)

      assert {:error,
              %ExAgent.RunError{
                reason: {:tool_execution_failed, "echo", {:jsonrpc_error, -32602}},
                partial: partial
              }} = ExAgent.resume(fixture.agent, fixture.approved, fixture.opts)

      record = assert_tool_outcome(fixture.store, partial, :failed, :failed)
      assert_rotated_post(ctx.first, unquote(version))
      refute_received {:catalogue_effect, _, _}
      refute_received :model_second
      assert {:ok, []} = Client.tools(fixture.client)
      assert {:error, :invalid_transition} = reconcile_catalogue(fixture.store, record)

      Agent.update(fixture.authority, fn {token, _} -> {token, :allowed} end)

      assert {:error, %ExAgent.RunError{}} =
               ExAgent.resume(fixture.agent, fixture.approved, fixture.opts)

      assert_rotated_post(ctx.first, unquote(version))
      refute_received {:catalogue_effect, _, _}
      assert :ok = Client.close(fixture.client)
    end

    if backend == :postgres, do: @tag(:postgres)

    test "MCP #{version} revocation leaves a lost result for reconciliation in #{backend}", ctx do
      fixture = catalogue_approval(ctx, unquote(backend), unquote(version))
      rotate_catalogue_credentials(fixture, :lose_reply)

      assert {:error, %ExAgent.RunError{partial: partial}} =
               ExAgent.resume(fixture.agent, fixture.approved, fixture.opts)

      record = assert_tool_outcome(fixture.store, partial, :unknown, :uncertain)
      assert_received {:catalogue_effect, "account-one", "effect"}
      assert_received :catalogue_reply_dropped
      refute_received :model_second

      Agent.update(fixture.authority, fn {token, _} -> {token, :revoked} end)
      assert {:ok, []} = Client.tools(fixture.client)

      assert {:error, %ExAgent.RunError{}} =
               ExAgent.resume(fixture.agent, fixture.approved, fixture.opts)

      assert {:ok, %{status: :ready, continuation: ref}} =
               reconcile_catalogue(fixture.store, record)

      assert {:ok, %{output: "done"} = result} = ExAgent.resume(fixture.agent, ref, fixture.opts)
      assert_tool_outcome(fixture.store, result, :succeeded, :completed)
      assert_rotated_post(ctx.first, unquote(version))
      refute_received {:catalogue_effect, _, _}
      assert :ok = Client.close(fixture.client)
    end
  end

  defp catalogue_store(ctx, :ets), do: {ctx.store, :ephemeral}

  defp catalogue_store(_ctx, :postgres) do
    namespace = Run.new_id("mcp-catalogue")
    {Store.scoped({Store.Postgres, ExAgent.TestRepo}, namespace), :durable}
  end

  defp catalogue_approval(ctx, backend, version) do
    {store, durability} = catalogue_store(ctx, backend)

    owner = self()
    authority = start_supervised!({Agent, fn -> {"synthetic-initial", :allowed} end}, id: :acl)

    remote_tool =
      ExAgent.Tool.new(
        name: "echo",
        parameters_json_schema: %{
          type: "object",
          properties: %{"text" => %{"type" => "string", "x-mcp-header" => "text"}}
        },
        call: fn ctx, %{"text" => text} ->
          send(owner, {:catalogue_effect, ctx.deps, text})
          text
        end
      )

    server_opts = [
      tools: [remote_tool],
      catalog_policy: fn %{principal: "account-one", kind: :tools, deadline: deadline} ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)
        {_, decision} = Agent.get(authority, & &1, remaining)
        {:ok, if(decision == :revoked, do: [], else: ["echo"])}
      end
    ]

    server = start_supervised!({Server, server_opts}, id: :catalogue)

    call_replica =
      if version == Modern.version(),
        do: start_supervised!({Server, server_opts}, id: :catalogue_call),
        else: server

    plug_opts = [
      protocol_version: version,
      authorize: fn conn ->
        {token, _} = Agent.get(authority, & &1)

        case Plug.Conn.get_req_header(conn, "authorization") do
          ["Bearer " <> ^token] -> {:ok, "account-one"}
          _ -> {:error, :unauthenticated}
        end
      end
    ]

    catalogue = MCPServerEndpoint.handler(server, plug_opts)
    dispatch = MCPServerEndpoint.handler(call_replica, plug_opts)

    HTTPServer.handler(ctx.first, fn
      %{json: %{"method" => "tools/call"}} = request ->
        case Agent.get(authority, &elem(&1, 1)) do
          :lose_reply ->
            {:plug, reply} = dispatch.(request)

            {:plug,
             fn socket ->
               {200, _, body} = reply.(socket)
               %{"result" => %{"isError" => false}} = Jason.decode!(body)
               send(owner, :catalogue_reply_dropped)
               :disconnect
             end}

          _ ->
            dispatch.(request)
        end

      request ->
        catalogue.(request)
    end)

    {client, tool, credentials} = rotating_tool(ctx.first, version)
    definition = agent(tool)

    run_opts =
      Keyword.update!(opts(store), :continuation, fn opts ->
        %{opts | durability: durability, active_time_limit_ms: nil}
      end)

    assert {:ok, %{status: :paused} = paused} = ExAgent.run(definition, "go", run_opts)

    %{
      agent: definition,
      approved: approve(store, paused),
      opts: run_opts,
      store: store,
      client: client,
      credentials: credentials,
      authority: authority
    }
  end

  defp rotate_catalogue_credentials(fixture, decision) do
    Agent.update(fixture.authority, fn _ -> {"synthetic-rotated", decision} end)
    Agent.update(fixture.credentials, fn {principal, _} -> {principal, "synthetic-rotated"} end)
  end

  defp reconcile_catalogue(store, record) do
    [{effect, _}] =
      Enum.filter(record["execution"]["effects"], fn {_, effect} ->
        effect["intent"]["kind"] == "tool"
      end)

    Continuation.reconcile(
      store,
      "conversation",
      effect,
      %{"status" => "succeeded", "data" => "effect"},
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: "verified",
      actor: :host,
      authorize: fn :host, :reconcile, _ -> {:ok, "operator"} end
    )
  end

  defp assert_rotated_post(remote, version) do
    assert [%{headers: headers}] = effects(remote)
    assert headers["authorization"] == "Bearer synthetic-rotated"
    if version == Modern.version(), do: assert(headers["mcp-param-text"] == "effect")
  end

  test "different HTTP endpoint or host principal cannot share a durable fingerprint", ctx do
    {_, first} = tool(ctx.first)
    {_, other_endpoint} = tool(ctx.second)
    {_, other_principal} = tool(ctx.first, identity("account-two"))
    assert ExAgent.Tool.definition(first) == ExAgent.Tool.definition(other_endpoint)
    assert ExAgent.Tool.definition(first) == ExAgent.Tool.definition(other_principal)
    assert {:ok, original} = Frame.fingerprint(first)
    assert {:ok, endpoint_hash} = Frame.fingerprint(other_endpoint)
    assert {:ok, principal_hash} = Frame.fingerprint(other_principal)
    refute original == endpoint_hash
    refute original == principal_hash
  end

  test "stdio preserves uncertainty after a send attempt or an unreadable reply" do
    for {source, reason, outcome, record_status} <- [
          {:oversized_frame, {:frame_too_large, 256}, :unknown, :uncertain},
          {:rejected_ack, {:send_failed, :rejected}, :unknown, :uncertain},
          {:rejected_request, {:send_failed, :rejected}, :unknown, :uncertain},
          {:lost_send_ack, {:send_failed, :rejected}, :unknown, :uncertain},
          {:malformed_result, :invalid_tool_result, :unknown, :uncertain},
          {:malformed_rpc_error, :invalid_jsonrpc, :unknown, :uncertain},
          {:method_with_result, {:jsonrpc_error, -32602}, :failed, :failed},
          {:ambiguous_reply, :invalid_jsonrpc, :unknown, :uncertain},
          {:duplicate_result, :duplicate_json_key, :unknown, :uncertain}
        ] do
      client = stdio_client(source)
      assert {:ok, [tool]} = Client.tools(client)
      store = Store.scoped({Store.ETS, __MODULE__}, Atom.to_string(source))
      run_opts = Keyword.delete(opts(store), :permissions)

      assert {:error,
              %ExAgent.RunError{
                reason: {:tool_execution_failed, "echo", ^reason},
                partial: partial
              }} = ExAgent.run(agent(tool), "go", run_opts)

      record = assert_tool_outcome(store, partial, outcome, record_status)
      assert partial.request_count == 1
      if source != :rejected_request, do: assert_received(:effect_recorded)
      refute_received :effect_recorded
      refute_received :model_second

      if source == :malformed_rpc_error,
        do: refute(Jason.encode!(record) =~ @malformed_stdio_error)

      if source == :method_with_result do
        # The fatal cause stays in RunError.reason, never in history.
        assert [%Part.ToolReturn{content: "The tool failed."}] =
                 for(
                   %Request{parts: parts} <- partial.messages,
                   %Part.ToolReturn{} = part <- parts,
                   do: part
                 )

        history = ExAgent.Message.to_json(partial.messages)
        stored = Jason.encode!(record)

        for diagnostic <- [
              @stdio_rejection["message"],
              @stdio_rejection["data"]["diagnostic"],
              @stdio_rejection["detail"]
            ] do
          refute history =~ diagnostic
          refute stored =~ diagnostic
        end
      end

      assert :ok = Client.close(client)
    end
  end

  for {source, reason} <- [
        wrong_rpc_version: :invalid_jsonrpc,
        malformed_text_block: :invalid_tool_result
      ] do
    test "a stdio #{source} cannot confirm a remote effect", ctx do
      client = stdio_client(unquote(source))
      {:ok, [tool]} = Client.tools(client)

      assert {:error,
              %ExAgent.RunError{
                reason: {:tool_execution_failed, "echo", unquote(reason)},
                partial: partial
              }} =
               ExAgent.run(agent(tool), "go", Keyword.delete(opts(ctx.store), :permissions))

      assert_tool_outcome(ctx.store, partial, :unknown, :uncertain)
      assert_received :effect_recorded
      refute_received :effect_recorded
      assert :ok = Client.close(client)
    end
  end

  for backend <- [:ets, :postgres] do
    if backend == :postgres, do: @tag(:postgres)
    @backend backend

    test "a host tool forwarding the direct MCP receipt requires reconciliation in #{backend}",
         ctx do
      client = stdio_client(:unconfirmed_effect)

      {store, durability} =
        case @backend do
          :ets ->
            {ctx.store, :ephemeral}

          :postgres ->
            namespace = Run.new_id("mcp-receipt")
            {Store.scoped({Store.Postgres, ExAgent.TestRepo}, namespace), :durable}
        end

      tool =
        ExAgent.Tool.new(
          name: "direct",
          takes_ctx: false,
          call: fn args -> Client.call_tool(client, "echo", args) end
        )

      definition = agent(tool)
      # Reconciliation resumes without an active-time limit after the lost receipt.
      run_opts = [
        continuation: %{
          opts(store)[:continuation]
          | active_time_limit_ms: nil,
            durability: durability
        }
      ]

      assert {:error,
              %ExAgent.RunError{
                reason: {:tool_execution_failed, "direct", :result_unconfirmed},
                partial: partial
              }} =
               ExAgent.run(definition, "go", run_opts)

      record = assert_tool_outcome(store, partial, :unknown, :uncertain)
      assert_received :effect_recorded
      refute_received :effect_recorded
      refute_received :model_second

      [{effect_id, _}] =
        Enum.filter(record["execution"]["effects"], fn {_, effect} ->
          effect["intent"]["kind"] == "tool"
        end)

      receipt = %{"status" => "succeeded", "data" => "recorded"}

      assert {:ok, %{status: :ready, continuation: ref}} =
               Continuation.reconcile(store, "conversation", effect_id, receipt,
                 record_id: record["record_id"],
                 revision: record["revision"],
                 operation_id: "verified",
                 actor: :host,
                 authorize: fn :host, :reconcile, _ -> {:ok, "operator"} end
               )

      assert {:ok, %{output: "done"}} = ExAgent.resume(definition, ref, run_opts)
      refute_received :effect_recorded
      assert :ok = Client.close(client)
    end
  end

  defp stdio_client(source) do
    owner = self()
    ref = make_ref()

    send_fun = fn ^ref, bytes ->
      case Jason.decode!(IO.iodata_to_binary(bytes)) do
        %{"method" => "initialize", "id" => id} ->
          stdio_result(ref, id, ExAgent.Test.MCPInitialize.result())

        %{"method" => "tools/list", "id" => id} ->
          stdio_result(ref, id, %{"tools" => [%{"name" => "echo"}]})

        %{"method" => "tools/call"} when source == :lost_send_ack ->
          send(owner, :effect_recorded)
          false

        %{"method" => "tools/call"} when source == :rejected_request ->
          false

        %{"method" => "tools/call", "id" => id} when source == :malformed_text_block ->
          send(owner, :effect_recorded)
          stdio_result(ref, id, %{"content" => [%{"type" => "text", "text" => 123}]})

        %{"method" => "tools/call", "id" => id} when source == :wrong_rpc_version ->
          send(owner, :effect_recorded)
          line = Jason.encode!(%{"jsonrpc" => "0.0", "id" => id, "error" => @stdio_rejection})
          send(self(), {ref, {:data, line <> "\n"}})

        %{"method" => "tools/call", "id" => id} when source == :unconfirmed_effect ->
          send(owner, :effect_recorded)

          send(
            self(),
            {ref,
             {:data,
              stdio_reply_line(id, %{"error" => %{"code" => -32004, "message" => "unconfirmed"}})}}
          )

        %{"method" => "tools/call", "id" => id} when source == :malformed_result ->
          send(owner, :effect_recorded)
          stdio_result(ref, id, %{"content" => nil})

        %{"method" => "tools/call", "id" => id} when source == :malformed_rpc_error ->
          send(owner, :effect_recorded)
          send(self(), {ref, {:data, stdio_reply_line(id, %{"error" => @malformed_stdio_error})}})

        %{"method" => "tools/call", "id" => id} when source == :method_with_result ->
          send(owner, :effect_recorded)

          invalid =
            stdio_reply_line(id, %{
              "method" => "sampling/createMessage",
              "result" => %{"content" => [%{"type" => "text", "text" => "wrong direction"}]}
            })

          send(
            self(),
            {ref, {:data, invalid <> stdio_reply_line(id, %{"error" => @stdio_rejection})}}
          )

        %{"method" => "tools/call", "id" => id} when source == :ambiguous_reply ->
          send(owner, :effect_recorded)

          reply = %{
            "jsonrpc" => "2.0",
            "id" => id,
            "result" => %{"content" => [%{"type" => "text", "text" => "receipt"}]},
            "error" => %{"code" => -32602, "message" => "rejected"}
          }

          send(self(), {ref, {:data, Jason.encode!(reply) <> "\n"}})

        %{"method" => "tools/call", "id" => id} when source == :duplicate_result ->
          send(owner, :effect_recorded)

          reply =
            ~s({"jsonrpc":"2.0","id":#{id},"result":{"isError":false,"isErr\\u006fr":true,"content":[{"type":"text","text":"receipt"}]}})

          send(self(), {ref, {:data, reply <> "\n"}})

        %{"method" => "tools/call"} ->
          send(owner, :effect_recorded)

          frame =
            if source == :oversized_frame,
              do: String.duplicate("x", 257),
              else: ~s({"jsonrpc":"2.0","method":"ping","id":"server-ping"})

          send(self(), {ref, {:data, frame <> "\n"}})

        %{"id" => "server-ping", "result" => %{}} ->
          false

        _ ->
          :ok
      end
    end

    {:ok, client} =
      Client.start_link(
        transport: {send_fun, ref},
        continuation_binding: identity(),
        max_frame_bytes: 256
      )

    on_exit(fn -> if Process.alive?(client), do: Client.close(client) end)
    client
  end

  defp stdio_result(ref, id, result) do
    send(self(), {ref, {:data, stdio_reply_line(id, %{"result" => result})}})
  end

  defp stdio_reply_line(id, fields),
    do: Jason.encode!(Map.merge(%{"jsonrpc" => "2.0", "id" => id}, fields)) <> "\n"

  test "approval refuses changed target before model or tool IO and remains usable by original",
       ctx do
    {_, first} = tool(ctx.first)
    {_, changed} = tool(ctx.second)
    original = agent(first)
    opts = opts(ctx.store)
    assert {:ok, %{status: :paused} = paused} = ExAgent.run(original, "go", opts)
    assert_receive :model_first
    reference = approve(ctx.store, paused)
    first_before = length(HTTPServer.journal(ctx.first))
    second_before = length(HTTPServer.journal(ctx.second))

    assert {:error, %{reason: :continuation_tools_changed}} =
             ExAgent.resume(agent(changed), reference, opts)

    refute_received :model_second
    assert length(HTTPServer.journal(ctx.first)) == first_before
    assert length(HTTPServer.journal(ctx.second)) == second_before
    assert effects(ctx.first) == [] and effects(ctx.second) == []
    assert {:ok, %{status: :approved}} = Continuation.get(ctx.store, "conversation")

    assert {:ok, %{status: :succeeded, output: "done", request_count: 2, tool_calls: 1}} =
             ExAgent.resume(original, reference, opts)

    assert_receive :model_second
    assert length(effects(ctx.first)) == 1 and effects(ctx.second) == []
    refute_received :model_first
  end

  test "principal change rejects before IO while same-principal credential rotation resumes once",
       ctx do
    {client, original_tool} = tool(ctx.first)
    {_, wrong_principal} = tool(ctx.first, identity("account-two"), "wrong-secret")
    {_, rotated} = tool(ctx.first, identity(), "rotated-secret")
    assert {:ok, original_hash} = Frame.fingerprint(original_tool)
    assert Frame.fingerprint(rotated) == {:ok, original_hash}
    assert ExAgent.Tool.definition(rotated) == ExAgent.Tool.definition(original_tool)
    opts = opts(ctx.store)
    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(original_tool), "go", opts)
    assert_receive :model_first
    reference = approve(ctx.store, paused)

    {:ok, %{record: before_record}} =
      Continuation.get(ctx.store, "conversation", diagnostics: true)

    bytes = Jason.encode!(before_record)

    for private <- [
          "first-secret",
          "rotated-secret",
          "wrong-secret",
          "fixture-session",
          "#PID",
          HTTPServer.url(ctx.first)
        ] do
      refute bytes =~ private
    end

    before = length(HTTPServer.journal(ctx.first))

    assert {:error, %{reason: :continuation_tools_changed}} =
             ExAgent.resume(agent(wrong_principal), reference, opts)

    assert length(HTTPServer.journal(ctx.first)) == before
    refute_received :model_second

    assert {:ok, %{record: ^before_record}} =
             Continuation.get(ctx.store, "conversation", diagnostics: true)

    assert :ok = GenServer.stop(client, :normal)

    assert {:ok, %{status: :succeeded, request_count: 2, tool_calls: 1}} =
             ExAgent.resume(agent(rotated), reference, opts)

    [effect] = effects(ctx.first)
    assert effect.headers["authorization"] == "Bearer rotated-secret"
    assert_receive :model_second
    refute_received :model_first
    assert {:error, _} = ExAgent.resume(agent(rotated), reference, opts)
    assert length(effects(ctx.first)) == 1

    {:ok, %{status: :completed, record: complete}} =
      Continuation.get(ctx.store, "conversation", diagnostics: true)

    refute Jason.encode!(complete) =~ "rotated-secret"
  end

  test "bound approval preserves schema and tighter authority", ctx do
    {_, bound} = tool(ctx.first)
    opts = opts(ctx.store)
    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(bound), "go", opts)
    assert_receive :model_first
    reference = approve(ctx.store, paused)
    before = length(HTTPServer.journal(ctx.first))
    changed = %{bound | parameters_json_schema: %{"type" => "object", "required" => ["new"]}}

    assert {:error, %{reason: :continuation_tools_changed}} =
             ExAgent.resume(agent(changed), reference, opts)

    assert length(HTTPServer.journal(ctx.first)) == before
    refute_received :model_second
    restricted = Keyword.put(opts, :permissions, Permissions.new!(default: :deny))

    assert {:ok, %{status: :succeeded} = result} =
             ExAgent.resume(agent(bound), reference, restricted)

    assert effects(ctx.first) == []

    assert [%Part.ToolReturn{status: :denied}] =
             for(
               message <- result.messages,
               part <- message.parts,
               match?(%Part.ToolReturn{}, part),
               do: part
             )

    assert_receive :model_second
    refute_received :model_first
  end

  test "a live credential source cannot change the approved principal", ctx do
    {client, tool, credentials} = rotating_tool(ctx.first)
    definition = agent(tool)
    config = opts(ctx.store)

    assert {:ok, %{status: :paused} = paused} = ExAgent.run(definition, "go", config)
    ref = approve(ctx.store, paused)
    before = HTTPServer.journal(ctx.first)

    Agent.update(credentials, fn _ -> {identity("account-two").principal, "synthetic-other"} end)

    assert {:error, {:mcp_headers, :principal_mismatch}} =
             Client.call_tool(client, tool.name, %{"text" => "effect"})

    assert HTTPServer.journal(ctx.first) == before
    assert {:ok, %{status: :approved}} = Continuation.get(ctx.store, "conversation")

    Agent.update(credentials, fn {_, _} -> {identity().principal, "synthetic-rotation"} end)
    assert {:ok, [rediscovered]} = Client.tools(client)
    assert Frame.fingerprint(rediscovered) == Frame.fingerprint(tool)
    assert {:ok, %{output: "done"}} = ExAgent.resume(definition, ref, config)
    assert [%{headers: %{"authorization" => "Bearer synthetic-rotation"}}] = effects(ctx.first)
  end

  for {reason, credentials} <- [
        unavailable: {:error, "synthetic-source-unavailable"},
        principal_mismatch: {%{"id" => "account-two", "version" => "1"}, "synthetic-other"}
      ] do
    test "a callback failure (#{reason}) on resume consumes approval before upload", ctx do
      {_client, tool, source} = rotating_tool(ctx.first)
      definition = agent(tool)
      config = opts(ctx.store)
      reason = unquote(reason)

      assert {:ok, %{status: :paused} = paused} = ExAgent.run(definition, "go", config)
      ref = approve(ctx.store, paused)
      Agent.update(source, fn _ -> unquote(Macro.escape(credentials)) end)

      assert {:error,
              %ExAgent.RunError{
                reason: {:tool_execution_failed, "echo", {:mcp_headers, ^reason}},
                partial: partial
              }} = ExAgent.resume(definition, ref, config)

      record = assert_tool_outcome(ctx.store, partial, :failed, :failed)
      assert effects(ctx.first) == []
      refute_received :model_second

      Agent.update(source, fn _ -> {identity().principal, "synthetic-restored"} end)
      current = Record.runtime_reference(record, "conversation")

      assert {:error, %ExAgent.RunError{reason: {:continuation_not_ready, :failed}}} =
               ExAgent.resume(definition, current, config)

      fresh = put_in(config, [:continuation, :id], "fresh-execution")
      assert {:ok, %{status: :paused} = next} = ExAgent.run(definition, "go", fresh)
      assert effects(ctx.first) == []

      assert {:ok, %{output: "done"}} =
               ExAgent.resume(definition, approve(ctx.store, next), fresh)

      assert [%{headers: %{"authorization" => "Bearer synthetic-restored"}}] = effects(ctx.first)
    end
  end

  test "a callback rotation after a lost tool receipt requires reconciliation", ctx do
    {client, tool, credentials} = rotating_tool(ctx.first)
    definition = agent(tool)
    opts = opts(ctx.store)
    config = Keyword.put(opts, :continuation, %{opts[:continuation] | active_time_limit_ms: nil})

    HTTPServer.handler(ctx.first, fn
      %{json: %{"method" => "tools/call"}} -> :disconnect
      request -> HTTPServer.normal(request)
    end)

    assert {:ok, %{status: :paused} = paused} = ExAgent.run(definition, "go", config)
    ref = approve(ctx.store, paused)
    Agent.update(credentials, fn {principal, _} -> {principal, "synthetic-lost-ack"} end)

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "echo", :http_transport_error},
              partial: partial
            } = failure} = ExAgent.resume(definition, ref, config)

    record = assert_tool_outcome(ctx.store, partial, :unknown, :uncertain)
    assert [%{headers: %{"authorization" => "Bearer synthetic-lost-ack"}}] = effects(ctx.first)
    refute_received :model_second

    for value <- ["synthetic-lost-ack", "synthetic-initial", "fixture-session"] do
      refute inspect(failure) =~ value
      refute Jason.encode!(record) =~ value
    end

    [{effect_id, _}] =
      Enum.filter(record["execution"]["effects"], fn {_, effect} ->
        effect["intent"]["kind"] == "tool"
      end)

    Agent.update(credentials, fn {principal, _} -> {principal, "synthetic-next"} end)
    assert {:ok, [_]} = Client.tools(client)

    assert {:error, %ExAgent.RunError{}} =
             ExAgent.resume(definition, partial.continuation, config)

    assert length(effects(ctx.first)) == 1

    assert {:ok, %{status: :ready, continuation: ready}} =
             Continuation.reconcile(
               ctx.store,
               "conversation",
               effect_id,
               %{"status" => "succeeded", "data" => "recorded"},
               record_id: record["record_id"],
               revision: record["revision"],
               operation_id: "verified",
               actor: :host,
               authorize: fn :host, :reconcile, _ -> {:ok, "operator"} end
             )

    assert {:ok, %{output: "done"}} = ExAgent.resume(definition, ready, config)
    assert length(effects(ctx.first)) == 1
    assert_receive :model_second
  end

  test "stateless approval binds the July revision and principal, and never replays a lost ack",
       ctx do
    {_, legacy} = tool(ctx.first)
    owner = self()

    HTTPServer.handler(ctx.first, fn
      %{json: %{"method" => "server/discover", "id" => id}} ->
        HTTPServer.json(
          id,
          Modern.result(%{
            "supportedVersions" => [Modern.version()],
            "capabilities" => %{"tools" => %{}}
          })
        )

      %{json: %{"method" => "tools/list", "id" => id}} = request ->
        {200, _, body} = HTTPServer.normal(request)
        HTTPServer.json(id, Modern.result(Jason.decode!(body)["result"]))

      %{json: %{"method" => "tools/call"}} ->
        send(owner, :effect_recorded)
        :disconnect
    end)

    modern = [protocol_version: Modern.version()]
    {_, first} = tool(ctx.first, identity(), "first-token", modern)
    {_, wrong} = tool(ctx.first, identity("account-two"), "wrong-token", modern)
    {_, rotated} = tool(ctx.first, identity(), "rotated-token", modern)

    assert ExAgent.Tool.definition(first) == ExAgent.Tool.definition(legacy)
    assert first.execution_binding["protocol_version"] == "2026-07-28"
    assert first.execution_binding["principal"] == identity().principal
    assert first.execution_binding == rotated.execution_binding

    opts = opts(ctx.store)
    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent(first), "go", opts)
    assert_receive :model_first
    reference = approve(ctx.store, paused)
    before = HTTPServer.journal(ctx.first)

    for changed <- [legacy, wrong] do
      assert {:error, %{reason: :continuation_tools_changed}} =
               ExAgent.resume(agent(changed), reference, opts)
    end

    assert HTTPServer.journal(ctx.first) == before
    refute_received :model_second

    assert {:error,
            %{reason: {:tool_execution_failed, "echo", :http_transport_error}, partial: partial}} =
             ExAgent.resume(agent(rotated), reference, opts)

    assert_tool_outcome(ctx.store, partial, :unknown, :uncertain)
    assert_received :effect_recorded
    assert {:error, _} = ExAgent.resume(agent(rotated), reference, opts)
    assert [%{headers: %{"authorization" => "Bearer rotated-token"}}] = effects(ctx.first)
    refute_received :model_second
    refute_received :effect_recorded
  end

  test "unbound MCP is ordinary-usable but fails closed before durable model/tool IO", ctx do
    {_, unbound} = tool(ctx.first, nil)
    assert {:error, :tool_continuation_binding_required} = Frame.fingerprint(unbound)
    before = length(HTTPServer.journal(ctx.first))

    assert {:error, %{reason: :tool_continuation_binding_required}} =
             ExAgent.run(agent(unbound), "go", opts(ctx.store))

    refute_received :model_first
    assert length(HTTPServer.journal(ctx.first)) == before
    assert {:ok, record} = Store.load_record(ctx.store, :agent, "conversation")
    assert record["execution"]["effects"] == %{}
    assert record["execution"]["progress"]["runtime"]["scope"]["operations"] == []

    assert {:ok, %{output: "done"}} =
             ExAgent.run(agent(unbound), "ordinary",
               permissions: Permissions.new!(default: :allow)
             )

    assert length(effects(ctx.first)) == 1
  end

  test "invalid private identities and credentialized target reject before transport IO", ctx do
    basic = [transport: :streamable_http, url: HTTPServer.url(ctx.first), finch: __MODULE__.Pool]

    for bad <- [
          [continuation_binding: %{endpoint: identity().endpoint}],
          [continuation_binding: %{identity() | principal: %{"id" => "account"}}],
          [continuation_binding: Map.put(identity(), :token, "private-secret")],
          [
            continuation_binding: identity(),
            url: HTTPServer.url(ctx.first) <> "?token=private-secret"
          ],
          [continuation_binding: identity(), url: HTTPServer.url(ctx.first) <> "#fragment"],
          [continuation_binding: identity(), url: "http://user:private-secret@127.0.0.1:1/mcp"]
        ] do
      assert {:stop, :invalid_mcp_continuation_binding} = Client.init(Keyword.merge(basic, bad))
    end

    assert HTTPServer.journal(ctx.first) == []
  end

  test "local fingerprints read legacy bytes while public URI aliases share a binding" do
    local = ExAgent.Tool.new(name: "local", takes_ctx: false, call: fn _ -> "ok" end)

    old = %{
      "definition" => ExAgent.Tool.definition(local),
      "kind" => "function",
      "takes_ctx" => false,
      "max_retries" => 1
    }

    assert {:ok, normalized} = ExAgent.Tool.JSON.normalize(old)
    legacy_hash = "1f910dea8447298d8eb6dddf89359435068ff41eee689fdd44234c4216d19214"
    current = Map.merge(normalized, %{"result_schema" => nil, "effect" => "write"})

    assert Frame.fingerprint_data(local, legacy_hash) == {:ok, normalized}
    assert Frame.fingerprint(local, legacy_hash) == {:ok, legacy_hash}
    assert Frame.fingerprint_data(local) == {:ok, current}
    assert Frame.fingerprint(local) == ExAgent.Continuation.Record.digest(current)
    config = [transport: :streamable_http, continuation_binding: identity()]

    assert {:ok, first} =
             ExAgent.MCP.Binding.from_options(config ++ [url: "https://EXAMPLE.invalid:443"])

    assert {:ok, ^first} =
             ExAgent.MCP.Binding.from_options(config ++ [url: "https://example.invalid/"])

    assert {:ok, changed} =
             ExAgent.MCP.Binding.from_options(config ++ [url: "https://example.invalid/other"])

    refute first == changed
    refute Map.has_key?(first, "url")
  end

  test "stdio discovery binds host references and the confirmed protocol without executable/env data" do
    owner = self()
    transport_ref = make_ref()

    send_fun = fn ^transport_ref, bytes ->
      request = Jason.decode!(IO.iodata_to_binary(bytes))
      send(owner, {:stdio_sent, request["method"]})

      result =
        case request["method"] do
          "initialize" ->
            send(owner, {:stdio_requested, request["params"]["protocolVersion"]})

            ExAgent.Test.MCPInitialize.result(%{
              "protocolVersion" => request["params"]["protocolVersion"]
            })

          "tools/list" ->
            %{
              "tools" => [
                %{
                  "name" => "echo",
                  "inputSchema" => %{"type" => "object"},
                  "annotations" => %{"readOnlyHint" => true}
                }
              ]
            }

          "tools/call" ->
            %{"content" => [%{"type" => "text", "text" => "done"}]}

          _ ->
            nil
        end

      if request["id"] != nil,
        do:
          send(
            self(),
            {transport_ref,
             {:data,
              Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result}) <>
                "\n"}}
          )
    end

    {:ok, client} =
      Client.start_link(
        transport: {send_fun, transport_ref},
        continuation_binding: identity(),
        command: "private-command",
        args: ["private-arg"],
        env: [{"TOKEN", "private-env"}]
      )

    on_exit(fn -> if Process.alive?(client), do: Client.close(client) end)
    assert {:ok, [bound]} = Client.tools(client)
    assert bound.effect == :read

    assert_receive {:stdio_requested, "2025-06-18"}

    legacy_hash = "c9ad4ac210217244b359360edf44c3820aa05b1ea598fa117994c200528d80b0"
    assert Frame.fingerprint(bound, legacy_hash) == {:ok, legacy_hash}
    assert {:ok, %{"result_schema" => nil} = descriptor} = Frame.fingerprint_data(bound)
    assert Frame.fingerprint(bound) == ExAgent.Continuation.Record.digest(descriptor)
    assert descriptor["execution_binding"]["transport"] == "stdio"
    assert descriptor["execution_binding"]["protocol_version"] == "2025-06-18"

    for private <- ["private-command", "private-arg", "private-env", "#PID", "#Reference"] do
      refute Jason.encode!(descriptor) =~ private
    end

    assert bound.call.(%{}) == {:ok, "done"}
    assert :ok = Client.close(client)
    assert_receive {:stdio_sent, "initialize"}
    assert_receive {:stdio_sent, "notifications/initialized"}
    assert_receive {:stdio_sent, "tools/list"}
    assert_receive {:stdio_sent, "tools/call"}

    # A 2.x record bound "2024-11-05": the pinned client keeps its fingerprint.
    {:ok, legacy} =
      Client.start_link(
        transport: {send_fun, transport_ref},
        continuation_binding: Map.put(identity(), :protocol_version, "2024-11-05")
      )

    assert_receive {:stdio_requested, "2024-11-05"}
    assert {:ok, [pinned]} = Client.tools(legacy)

    legacy_hash = "b7bcb091a24e1631d42cb0c58057a6c052027325a3a534da8aeaa28b40b4b4c7"
    assert Frame.fingerprint(pinned, legacy_hash) == {:ok, legacy_hash}

    assert :ok = Client.close(legacy)

    mismatched = fn ref, bytes ->
      request = Jason.decode!(IO.iodata_to_binary(bytes))
      send(owner, {:mismatch_sent, request["method"]})

      send(
        self(),
        {ref,
         {:data,
          Jason.encode!(%{
            "jsonrpc" => "2.0",
            "id" => request["id"],
            "result" => ExAgent.Test.MCPInitialize.result(%{"protocolVersion" => "2024-11-05"})
          }) <> "\n"}}
      )
    end

    assert {:stop, :mcp_protocol_binding_mismatch} =
             Client.init(transport: {mismatched, make_ref()}, continuation_binding: identity())

    assert_receive {:mismatch_sent, "initialize"}
    refute_receive {:mismatch_sent, "notifications/initialized"}, 0
    refute_receive {:mismatch_sent, "tools/list"}, 0
  end

  test "transport/protocol/reference changes are in the durable fingerprint" do
    spec = %{"name" => "echo", "inputSchema" => %{"type" => "object"}}
    assert {:ok, stdio} = ExAgent.MCP.Binding.from_options(continuation_binding: identity())

    assert {:ok, http} =
             ExAgent.MCP.Binding.from_options(
               continuation_binding: identity(),
               transport: :streamable_http,
               url: "https://example.invalid/mcp"
             )

    original = ExAgent.MCP.Protocol.to_tool(spec, fn _, _ -> "ordinary" end, stdio)
    assert {:ok, hash} = Frame.fingerprint(original)

    for changed <- [
          Map.put(stdio, "protocol_version", "2024-11-05"),
          http,
          put_in(stdio, ["endpoint", "version"], "2"),
          put_in(stdio, ["principal", "version"], "2")
        ] do
      tool = ExAgent.MCP.Protocol.to_tool(spec, fn _, _ -> "ordinary" end, changed)
      assert ExAgent.Tool.definition(tool) == ExAgent.Tool.definition(original)
      assert {:ok, other_hash} = Frame.fingerprint(tool)
      refute hash == other_hash
    end

    assert {:error, :tool_continuation_binding_required} =
             Frame.fingerprint(ExAgent.MCP.Protocol.to_tool(spec, fn _, _ -> "ordinary" end))

    assert {:error, :tool_continuation_binding_required} =
             Frame.fingerprint(ExAgent.MCP.Protocol.to_tool(spec, fn _, _ -> "ordinary" end, nil))
  end

  test "RequestData2 validates exact bound descriptors, independently of matching digests", ctx do
    alias ExAgent.Frame10OperationsFixture, as: F
    alias ExAgent.Continuation.{Record, RequestData}
    record = F.started(ctx.store)
    root = F.root(record)
    node = root["children"]["B"]
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    {_, bound} = tool(ctx.first)

    run = %{
      prepared_tools: %{bound.name => bound},
      settings: %ExAgent.ModelSettings{},
      request_messages: nil,
      messages: messages,
      params: %{
        output_mode: :text,
        allow_text_output: true,
        output_object: nil,
        output_tools: [],
        instructions: []
      }
    }

    assert {:ok, data} = RequestData.capture(run, node["frame"], %{model_ref: F.ref()}, root)
    assert RequestData.valid10?(data)
    descriptor = data["tool_descriptors"][bound.name]
    assert descriptor["execution_binding"] == bound.execution_binding

    legacy = descriptor |> Map.put("kind", "unapproved") |> Map.delete("result_schema")
    {:ok, legacy_hash} = Record.digest(legacy)

    assert RequestData.valid10?(
             data
             |> put_in(["tool_descriptors", bound.name], legacy)
             |> put_in(["tools", bound.name], legacy_hash)
           )

    for invalid <- [
          Map.put(bound.execution_binding, "remote_name", ""),
          Map.put(bound.execution_binding, "remote_name", String.duplicate("x", 129)),
          Map.put(bound.execution_binding, "binding_version", 1.0),
          Map.put(bound.execution_binding, "credentials", "synthetic-private"),
          Map.delete(bound.execution_binding, "principal"),
          Map.put(bound.execution_binding, "target_hash", "bad"),
          Map.put(bound.execution_binding, "protocol_version", "other")
        ] do
      descriptor = Map.put(descriptor, "execution_binding", invalid)
      {:ok, digest} = Record.digest(descriptor)

      corrupt =
        data
        |> put_in(["tool_descriptors", bound.name], descriptor)
        |> put_in(["tools", bound.name], digest)

      refute RequestData.valid10?(corrupt)
    end
  end

  @tag timeout: 60_000
  test "fresh VMs restore approval bytes, reject retargeting and rotate same-principal credentials once",
       ctx do
    artifacts = System.get_env("EXAGENT_MCP_BINDING_ARTIFACTS")

    directory =
      Path.join(
        artifacts || System.tmp_dir!(),
        "mcp-binding-vm-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(directory)
    unless artifacts, do: on_exit(fn -> File.rm_rf!(directory) end)

    handler = fn
      %{json: %{"method" => "initialize", "id" => id}} ->
        HTTPServer.initialize(id, "session-#{System.unique_integer([:positive])}")

      request ->
        HTTPServer.normal(request)
    end

    HTTPServer.handler(ctx.first, handler)
    HTTPServer.handler(ctx.second, handler)
    build_lib = :code.lib_dir(:exagent) |> to_string() |> Path.dirname()
    beams = Path.wildcard(Path.join([build_lib, "*", "ebin"]))
    assert Enum.any?(beams, &(Path.basename(Path.dirname(&1)) == "exagent"))

    common =
      [
        "-i",
        "PATH=" <> System.get_env("PATH"),
        "HOME=" <> System.user_home!(),
        "LANG=C.UTF-8",
        "ERL_FLAGS=+S 4:4",
        "EXAGENT_OFFLINE=1",
        System.find_executable("elixir")
      ] ++
        Enum.flat_map(beams, &["-pa", &1]) ++ ["test/support/mcp_binding_vm.exs"]

    phase = fn name, remote ->
      {output, code} =
        System.cmd("/usr/bin/env", common ++ [name, directory, HTTPServer.url(remote)],
          stderr_to_stdout: true
        )

      assert code == 0, output
      File.read!(Path.join(directory, name <> ".json")) |> Jason.decode!()
    end

    paused = phase.("pause", ctx.first)
    assert paused["status"] == "paused" and paused["client_closed"]
    assert effects(ctx.first) == [] and effects(ctx.second) == []
    assert File.read!(Path.join(directory, "models.txt")) == "model-first\n"
    pending_bytes = File.read!(Path.join(directory, "record.json"))

    for private <- [
          "synthetic-first-secret",
          "synthetic-rotated-secret",
          "session-",
          "#PID",
          HTTPServer.url(ctx.first)
        ] do
      refute pending_bytes =~ private
    end

    assert phase.("approve", ctx.first)["status"] == "approved"
    approved_bytes = File.read!(Path.join(directory, "record.json"))

    for {name, remote} <- [{"wrong-target", ctx.second}, {"wrong-principal", ctx.first}] do
      assert phase.(name, remote)["status"] == "rejected"
      assert File.read!(Path.join(directory, "record.json")) == approved_bytes
      assert File.read!(Path.join(directory, "models.txt")) == "model-first\n"
      assert effects(ctx.first) == [] and effects(ctx.second) == []
    end

    resumed = phase.("resume", ctx.first)

    assert resumed["status"] == "succeeded" and resumed["client_closed"] and
             resumed["pool_closed"]

    assert resumed["run_id"] == paused["run_id"]
    assert resumed["request_count"] == 2 and resumed["tool_calls"] == 1
    assert File.read!(Path.join(directory, "models.txt")) == "model-first\nmodel-second\n"
    [effect] = effects(ctx.first)
    assert effect.headers["authorization"] == "Bearer synthetic-rotated-secret"
    assert effects(ctx.second) == []
    finalized = File.read!(Path.join(directory, "record.json"))
    refute finalized =~ "synthetic-rotated-secret"
    refute finalized =~ "session-"
    assert Jason.decode!(finalized)["execution"]["state"] == "completed"

    File.write!(
      Path.join(directory, "verified.json"),
      Jason.encode!(%{vm_phases: 5, effects: 1, request_count: 2, tool_calls: 1})
    )
  end
end
