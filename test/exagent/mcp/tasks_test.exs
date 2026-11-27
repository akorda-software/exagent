defmodule ExAgent.MCP.TasksTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Coordination, Store, TestRepo}
  alias ExAgent.Continuation.DeferredCall
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.MCP.Client
  alias ExAgent.MCP.Client.Tasks
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Test.DocumentationSnippet
  alias ExAgent.Test.MCPHTTPServer, as: Peer

  @capability "io.modelcontextprotocol/tasks"
  @client_capabilities "io.modelcontextprotocol/clientCapabilities"
  @version "2026-07-28"
  @task_id "remote-task-469df48b"
  @schema %{
    "type" => "object",
    "properties" => %{"receipt" => %{"type" => "string"}},
    "required" => ["receipt"]
  }

  setup context do
    remote = start_supervised!({Peer, owner: self()})
    start_supervised!({Finch, name: __MODULE__.Pool, pools: %{default: [protocols: [:http1]]}})
    %{remote: remote, store: Store.scoped(backend(context[:backend]), "mcp-tasks")}
  end

  test "a delegated task creation pauses the Frame3 root and is reconciled by task ID",
       %{remote: remote, store: store} do
    install(remote, fn
      "tools/call", id -> created(id)
      "tasks/get", id -> completed(id)
    end)

    {:ok, [tool]} = remote |> connect() |> Client.tools()
    opts = continuation(store)

    child_refs =
      opts[:continuation]
      |> Map.take([:policy, :model_ref, :model_codec])
      |> Map.put(:definition, ref("child"))

    delegate =
      Coordination.delegation_tool(agent(tool), name: "delegate", continuation: child_refs)

    invocation = %ToolCall{
      tool_name: "delegate",
      tool_call_id: "delegate",
      args: %{"prompt" => "render"}
    }

    root =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [invocation]}, "root done"]},
        tools: [delegate]
      )

    assert {:ok, %{status: :paused, run_id: root_id}} = ExAgent.run(root, "render", opts)

    assert {:ok,
            [
              %DeferredCall{
                kind: :external,
                meta: %{"task_id" => @task_id},
                delegation_path: [%{parent_run_id: ^root_id}]
              } = call
            ]} = Continuation.pending(store, "run")

    assert ["tools/call"] == Enum.map(tool_requests(remote), &method/1)
    assert {:ok, %{continuation: reference}} = reconcile(store, call, admin(call, tool))
    assert {:ok, %{output: "root done", run_id: ^root_id}} = ExAgent.resume(root, reference, opts)
    assert_received {:tool_return, :succeeded, %{"receipt" => "rendered"}}
    assert ["tools/call", "tasks/get"] == Enum.map(tool_requests(remote), &method/1)
  end

  test "negotiated calls poll once per interval within the live call and project the final result",
       %{remote: remote} do
    pending = start_supervised!({Agent, fn -> true end})

    install(remote, fn
      "tools/call", id ->
        Agent.update(pending, fn _ -> true end)
        created(id)

      "tasks/get", id ->
        if Agent.get_and_update(pending, &{&1, false}) do
          Peer.json(id, complete(task(@task_id, "working")))
        else
          completed(id)
        end
    end)

    client = connect(remote)
    assert {:ok, "rendered"} = Client.call_tool(client, "echo", %{"text" => "start"})

    assert {:ok, [tool]} = Client.tools(client)
    assert %{effect: :write, reconcile: reconcile} = tool
    assert is_function(reconcile, 2)

    for run <- [fn agent -> ExAgent.run(agent, "render") end, &stream_run/1] do
      assert {:ok, %{output: "done"}} = run.(agent(tool))
      assert_received {:tool_return, :succeeded, %{"receipt" => "rendered"}}
    end

    assert Enum.map(tool_requests(remote), &method/1) ==
             List.flatten(List.duplicate(["tools/call", "tasks/get", "tasks/get"], 3))

    for request <- tool_requests(remote) do
      assert get_in(request.json, ["params", "_meta", @client_capabilities, "extensions"]) ==
               %{@capability => %{}}

      assert request.headers["mcp-method"] == method(request)
      assert request.headers["mcp-protocol-version"] == @version

      assert request.headers["mcp-name"] ==
               if(method(request) == "tools/call", do: "echo", else: @task_id)
    end
  end

  test "no advertised capability selects an ordinary call before dispatch", %{remote: remote} do
    install(remote, fn "tools/call", id -> Peer.json(id, complete(tool_result())) end, false)
    client = connect(remote)
    assert {:ok, [tool]} = Client.tools(client)
    assert %{reconcile: nil, takes_ctx: false, effect: :read} = tool
    assert {:ok, "rendered"} = Client.call_tool(client, "echo", %{"text" => "start"})
    assert [request] = tool_requests(remote)
    assert request.json["params"]["_meta"][@client_capabilities] == %{}
  end

  test "an opted-in server can return an ordinary result on the single call", %{remote: remote} do
    install(remote, fn "tools/call", id -> Peer.json(id, complete(tool_result())) end)
    client = connect(remote)
    assert {:ok, "rendered"} = Client.call_tool(client, "echo", %{"text" => "start"})
    assert [%{json: %{"method" => "tools/call"}}] = tool_requests(remote)
  end

  test "an unsolicited task leaves the call unconfirmed and never polls", %{remote: remote} do
    install(remote, fn "tools/call", id -> created(id) end)
    client = connect(remote, tasks: false)

    assert {:error, {:result_unconfirmed, :unsupported_result_type}} =
             Client.call_tool(client, "echo", %{"text" => "start"})

    assert {:error, :mcp_tasks_unavailable} = Tasks.get_task(client, @task_id)
    assert ["tools/call"] == Enum.map(tool_requests(remote), &method/1)
  end

  test "the aggregate deadline bounds poll cadence and transport time", %{remote: remote} do
    install(remote, fn "tools/call", id ->
      Peer.json(
        id,
        task(@task_id, "working")
        |> Map.merge(%{
          "resultType" => "task",
          "pollIntervalMs" => 2_000
        })
      )
    end)

    client = connect(remote)

    assert {:error, {:result_unconfirmed, :timeout}} =
             Client.call_tool(client, "echo", %{"text" => "start"})

    assert ["tools/call"] == Enum.map(tool_requests(remote), &method/1)
  end

  test "a malformed creation and a mismatched poll cannot confirm a tool", %{remote: remote} do
    install(remote, fn "tools/call", id -> created(id, "") end)
    client = connect(remote)

    assert {:error, {:result_unconfirmed, :invalid_task_result}} =
             Client.call_tool(client, "echo", %{"text" => "start"})

    install(remote, fn
      "tools/call", id -> created(id)
      "tasks/get", id -> completed(id, "another-task")
    end)

    assert {:error, {:result_unconfirmed, :invalid_task_result}} =
             Client.call_tool(client, "echo", %{"text" => "start"})

    assert ["tools/call", "tools/call", "tasks/get"] ==
             Enum.map(tool_requests(remote), &method/1)
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "a durable creation survives a client restart and a cut during polling on #{backend}",
         %{remote: remote, store: store} do
      verify_restart_and_recovery(remote, store)
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "a forgotten task on #{backend} requires independent evidence after cancellation",
         %{remote: remote, store: store} do
      verify_forgotten_task(remote, store)
    end
  end

  defp verify_restart_and_recovery(remote, store) do
    install(remote, fn "tools/call", id -> created(id) end)
    client = connect(remote)
    {:ok, [tool]} = Client.tools(client)
    opts = continuation(store)

    assert {:ok, %{status: :paused}} = ExAgent.run(agent(tool), "render", opts)
    assert {:ok, [%DeferredCall{} = call]} = Continuation.pending(store, "run")
    assert call.meta["task_id"] == @task_id
    refute call.call_ref == @task_id
    refute inspect(call) =~ @task_id
    assert [%{json: %{"method" => "tools/call"}}] = tool_requests(remote)
    assert :ok = Client.close(client)

    install(remote, fn "tasks/get", id -> cut(completed(id)) end)

    wrong =
      connect(remote, continuation_binding: %{endpoint: ref("peer"), principal: ref("other")})

    {:ok, [wrong_identity]} = Client.tools(wrong)
    assert {:error, :tool_mismatch} = reconcile(store, call, admin(call, wrong_identity))
    assert :ok = Client.close(wrong)

    replacement = connect(remote)
    {:ok, [fresh]} = Client.tools(replacement)
    authorization = admin(call, fresh)

    denied = Keyword.put(authorization, :authorize, fn _, _, _ -> :deny end)
    assert {:error, :unauthorized} = reconcile(store, call, denied)
    assert length(tool_requests(remote)) == 1

    assert {:error, :execution_uncertain} = reconcile(store, call, authorization)
    assert {:ok, %{status: :pending, revision: revision}} = Continuation.get(store, "run")
    assert revision == call.revision

    install(remote, fn "tasks/get", id -> completed(id) end)
    assert {:ok, %{continuation: ref, pending: 0}} = reconcile(store, call, authorization)
    assert {:ok, %{replayed: true, continuation: ^ref}} = reconcile(store, call, authorization)
    assert {:ok, %{output: "done"}} = ExAgent.resume(agent(fresh), ref, opts)
    assert_received {:tool_return, :succeeded, %{"receipt" => "rendered"}}

    assert ["tools/call", "tasks/get", "tasks/get"] == Enum.map(tool_requests(remote), &method/1)
    assert Enum.all?(tl(tool_requests(remote)), &(&1.json["params"]["taskId"] == @task_id))
  end

  # QA-w28a M2: a lookup rejection leaves the original execution uncertain.
  defp verify_forgotten_task(remote, store) do
    install(remote, fn
      "tools/call", id -> created(id)
      "tasks/get", id -> rpc_error(id, -32602, "Unknown task")
    end)

    client = connect(remote)
    {:ok, [tool]} = Client.tools(client)
    assert {:ok, %{status: :paused}} = ExAgent.run(agent(tool), "render", continuation(store))
    assert {:ok, [%DeferredCall{} = call]} = Continuation.pending(store, "run")
    assert {:error, :mcp_task_unknown} = Tasks.get_task(client, call.meta["task_id"])
    assert {:error, :execution_uncertain} = reconcile(store, call, admin(call, tool))
    assert {:ok, [%DeferredCall{revision: revision}]} = Continuation.pending(store, "run")
    assert revision == call.revision

    assert {:ok, %{status: :uncertain, pending: 1}} =
             Continuation.decide(store, "run", :cancel,
               record_id: call.record_id,
               revision: revision,
               operation_id: "cancel-forgotten",
               actor: :host,
               authorize: fn :host, :cancel, _ -> {:ok, "host"} end
             )

    assert {:ok, [%DeferredCall{} = stuck]} = Continuation.pending(store, "run")
    assert {:error, :execution_uncertain} = reconcile(store, stuck, admin(stuck, tool))

    snippet =
      DocumentationSnippet.block(
        "docs/guides/mcp.md",
        "### Reconcile a task the peer no longer knows"
      )

    bindings = [
      store: store,
      call: stuck,
      tool: tool,
      operation_id: "operator-evidence",
      actor: :host,
      authorize: admin(stuck, tool)[:authorize],
      lookup_terminal_evidence: fn key, @task_id when is_binary(key) -> {:ok, :failed} end
    ]

    assert {{:error, :execution_uncertain}, _} =
             DocumentationSnippet.eval(
               snippet,
               Keyword.put(bindings, :lookup_terminal_evidence, fn _, _ -> :unknown end)
             )

    assert {{:ok, %{status: :cancelled, continuation: nil, pending: 0}}, _} =
             DocumentationSnippet.eval(snippet, bindings)

    assert {{:ok, %{replayed: true}}, _} = DocumentationSnippet.eval(snippet, bindings)
    assert {:ok, []} = Continuation.pending(store, "run")

    assert ["tools/call", "tasks/get", "tasks/get", "tasks/get"] ==
             Enum.map(tool_requests(remote), &method/1)
  end

  test "a cut before the creation ack leaves no handle and does not dispatch a second call",
       %{remote: remote, store: store} do
    install(remote, fn "tools/call", id -> cut(created(id)) end)
    {:ok, [tool]} = remote |> connect() |> Client.tools()
    assert {:error, %ExAgent.RunError{}} = ExAgent.run(agent(tool), "render", continuation(store))

    assert {:ok, %{status: :uncertain, retryable_effects: [], effects: effects} = run} =
             Continuation.get(store, "run")

    assert %{state: :uncertain, effect_id: id} = Enum.find(effects, &(&1.kind == :tool))
    assert {:ok, []} = Continuation.pending(store, "run")

    assert {:error, :execution_uncertain} =
             Continuation.reconcile_tool(store, "run", id, admin(run, tool))

    assert ["tools/call"] == Enum.map(tool_requests(remote), &method/1)
  end

  test "cancel acknowledges intent and the same handle can still complete", %{remote: remote} do
    install(remote, fn
      "tools/call", id -> created(id)
      "tasks/cancel", id -> Peer.json(id, complete(%{}))
      "tasks/get", id -> completed(id)
    end)

    client = connect(remote)

    assert {:task, %{"taskId" => @task_id}} =
             Tasks.start_tool(client, "echo", %{"text" => "start"})

    assert :ok = Tasks.cancel_task(client, @task_id)

    assert {:ok, %{"taskId" => @task_id, "status" => "completed", "result" => result}} =
             Tasks.get_task(client, @task_id)

    assert result == tool_result()

    assert ["tools/call", "tasks/cancel", "tasks/get"] ==
             Enum.map(tool_requests(remote), &method/1)
  end

  test "an authorization challenge while polling cannot confirm the original effect",
       %{remote: remote} do
    challenge = %{
      resource_metadata: "https://mcp.example.test/.well-known/oauth-protected-resource",
      scope: "task:read",
      error: "insufficient_scope"
    }

    install(remote, fn
      "tools/call", id ->
        created(id)

      "tasks/get", _ ->
        {403,
         [
           {"www-authenticate",
            ~s(Bearer resource_metadata="#{challenge.resource_metadata}", scope="task:read", error="insufficient_scope")}
         ], ""}
    end)

    client = connect(remote)
    assert {:error, {:authorization_required, ^challenge}} = Tasks.get_task(client, @task_id)

    assert {:error, {:result_unconfirmed, {:authorization_required, ^challenge}}} =
             Client.call_tool(client, "echo", %{"text" => "start"})

    assert ["tasks/get", "tools/call", "tasks/get"] ==
             Enum.map(tool_requests(remote), &method/1)
  end

  test "unknown task IDs are distinct from the task's own execution error", %{remote: remote} do
    install(remote, fn
      "tools/call", id -> created(id)
      "tasks/get", id -> rpc_error(id, -32602, "Task has expired")
      "tasks/cancel", id -> rpc_error(id, -32602, "Unknown task")
    end)

    client = connect(remote)
    assert {:error, :mcp_task_unknown} = Tasks.cancel_task(client, @task_id)

    assert {:error, {:result_unconfirmed, :mcp_task_unknown}} =
             Client.call_tool(client, "echo", %{"text" => "start"})

    assert ["tasks/cancel", "tools/call", "tasks/get"] ==
             Enum.map(tool_requests(remote), &method/1)

    install(remote, fn
      "tools/call", id ->
        created(id)

      "tasks/get", id ->
        result =
          Map.put(task(@task_id, "failed"), "error", %{
            "code" => -32602,
            "message" => "Invalid args"
          })

        Peer.json(id, complete(result))
    end)

    assert {:error, {:jsonrpc_error, -32602}} =
             Client.call_tool(client, "echo", %{"text" => "start"})
  end

  test "C7 leaves a cancelled run closed after the remote task settles", %{
    remote: remote,
    store: store
  } do
    install(remote, fn
      "tools/call", id -> created(id)
      "tasks/cancel", id -> Peer.json(id, complete(%{}))
      "tasks/get", id -> Peer.json(id, complete(task(@task_id, "working")))
    end)

    client = connect(remote)
    {:ok, [tool]} = Client.tools(client)
    assert {:ok, %{status: :paused}} = ExAgent.run(agent(tool), "render", continuation(store))
    assert {:ok, [%DeferredCall{} = original]} = Continuation.pending(store, "run")

    assert {:ok, %{status: :uncertain, continuation: nil}} =
             Continuation.decide(store, "run", :cancel,
               record_id: original.record_id,
               revision: original.revision,
               operation_id: "cancel-run",
               actor: :host,
               authorize: fn :host, :cancel, _ -> {:ok, "host"} end
             )

    assert :ok = Tasks.cancel_task(client, @task_id)
    assert {:ok, [%DeferredCall{} = call]} = Continuation.pending(store, "run")
    assert {:error, :execution_uncertain} = reconcile(store, call, admin(call, tool))

    install(remote, fn "tasks/get", id -> Peer.json(id, complete(task(@task_id, "cancelled"))) end)

    assert {:ok, %{status: :cancelled, continuation: nil, pending: 0}} =
             reconcile(store, call, admin(call, tool))

    assert ["tools/call", "tasks/cancel", "tasks/get", "tasks/get"] ==
             Enum.map(tool_requests(remote), &method/1)
  end

  test "a completed task with isError is a confirmed domain result", %{
    remote: remote,
    store: store
  } do
    install(remote, fn
      "tools/call", id ->
        created(id)

      "tasks/get", id ->
        result = %{
          "isError" => true,
          "content" => [%{"type" => "text", "text" => "render refused"}]
        }

        Peer.json(id, complete(Map.put(task(@task_id, "completed"), "result", result)))
    end)

    {:ok, [tool]} = remote |> connect() |> Client.tools()
    opts = continuation(store)
    assert {:ok, %{status: :paused}} = ExAgent.run(agent(tool), "render", opts)
    assert {:ok, [%DeferredCall{} = call]} = Continuation.pending(store, "run")
    assert {:ok, %{continuation: ref}} = reconcile(store, call, admin(call, tool))
    assert {:ok, %{output: "done"}} = ExAgent.resume(agent(tool), ref, opts)
    assert_received {:tool_return, :tool_error, "render refused"}
    assert ["tools/call", "tasks/get"] == Enum.map(tool_requests(remote), &method/1)
  end

  for {runtime, kind} <- [{Composition, :sequence}, {Flow, :parallel}] do
    test "#{inspect(runtime)} uses synchronous calls in a durable workflow", %{
      remote: remote,
      store: store
    } do
      runtime = unquote(runtime)
      install(remote, fn "tools/call", id -> Peer.json(id, complete(tool_result())) end)
      {:ok, [tool]} = remote |> connect() |> Client.tools()
      config = continuation(store)[:continuation]

      leaf =
        config
        |> Map.take([:definition, :policy, :model_ref, :model_codec])
        |> Map.merge(%{id: "leaf", agent: agent(tool), output_ref: ref("output")})

      workflow =
        runtime.new(kind: unquote(kind), id: "tasks-workflow", version: "1", steps: [leaf])

      config = Map.drop(config, [:definition, :model_ref, :model_codec])
      assert {:ok, _} = runtime.run(workflow, "render", continuation: config)
      assert_received {:tool_return, :succeeded, %{"receipt" => "rendered"}}
      assert [request] = tool_requests(remote)
      assert request.json["params"]["_meta"][@client_capabilities] == %{}
    end
  end

  defp stream_run(agent) do
    agent
    |> ExAgent.run_stream("render")
    |> Enum.to_list()
    |> List.last()
    |> then(fn
      {:result, result} -> {:ok, result}
      {:error, error} -> {:error, error}
    end)
  end

  defp connect(remote, opts \\ []) do
    {:ok, client} =
      Client.start_link(
        Keyword.merge(
          [
            transport: :streamable_http,
            protocol_version: @version,
            tasks: true,
            url: Peer.url(remote),
            finch: __MODULE__.Pool,
            timeout: 1_500,
            continuation_binding: %{
              endpoint: ref("peer"),
              principal: ref("actor")
            }
          ],
          opts
        )
      )

    Process.unlink(client)
    on_exit(fn -> if Process.alive?(client), do: Client.close(client) end)
    client
  end

  defp install(remote, answer, advertise? \\ true) do
    Peer.handler(remote, fn %{json: %{"method" => method, "id" => id}} = request ->
      case method do
        "server/discover" ->
          caps = if advertise?, do: %{"extensions" => %{@capability => %{}}}, else: %{}
          Peer.json(id, complete(%{"supportedVersions" => [@version], "capabilities" => caps}))

        "tools/list" ->
          {200, _, data} = Peer.normal(request)
          [tool] = Jason.decode!(data)["result"]["tools"]

          tool =
            Map.merge(tool, %{
              "outputSchema" => @schema,
              "annotations" => %{"readOnlyHint" => true}
            })

          Peer.json(id, complete(%{"tools" => [tool]}))

        _ ->
          answer.(method, id)
      end
    end)
  end

  defp created(id, task_id \\ @task_id),
    do: Peer.json(id, Map.put(task(task_id, "working"), "resultType", "task"))

  defp completed(id, task_id \\ @task_id),
    do: Peer.json(id, complete(Map.put(task(task_id, "completed"), "result", tool_result())))

  defp tool_result,
    do: %{
      "content" => [%{"type" => "text", "text" => "rendered"}],
      "structuredContent" => %{"receipt" => "rendered"}
    }

  defp task(task_id, status),
    do: %{
      "taskId" => task_id,
      "status" => status,
      "createdAt" => "2026-11-26T00:00:00Z",
      "lastUpdatedAt" => "2026-11-26T00:00:00Z",
      "ttlMs" => nil,
      "pollIntervalMs" => 1
    }

  defp complete(result), do: Map.put(result, "resultType", "complete")

  defp rpc_error(id, code, message) do
    {200, [{"content-type", "application/json"}],
     Jason.encode!(%{
       "jsonrpc" => "2.0",
       "id" => id,
       "error" => %{"code" => code, "message" => message}
     })}
  end

  defp cut({200, _, bytes}) do
    {:plug,
     fn socket ->
       :ok =
         :gen_tcp.send(socket, [
           "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: ",
           Integer.to_string(byte_size(bytes)),
           "\r\nconnection: close\r\n\r\n",
           binary_part(bytes, 0, 20)
         ])

       :disconnect
     end}
  end

  defp method(request), do: request.json["method"]

  defp tool_requests(remote),
    do: Enum.reject(Peer.journal(remote), &(method(&1) in ["server/discover", "tools/list"]))

  defp agent(tool) do
    caller = self()

    ExAgent.new(
      model: %TestModel{
        script: [
          {:tool_calls,
           [%ToolCall{tool_name: "echo", tool_call_id: "one", args: %{"text" => "start"}}]},
          fn messages, _ ->
            part = Enum.find(ExAgent.Message.parts(messages), &match?(%ToolReturn{}, &1))
            send(caller, {:tool_return, part.status, part.content})
            "done"
          end
        ]
      },
      tools: [tool]
    )
  end

  defp continuation(store) do
    [
      continuation: %{
        id: "run",
        store: store,
        durability: Store.capabilities(store).durability,
        expires_at: nil,
        lease_ms: 60_000,
        definition: ref("agent"),
        policy: ref("policy"),
        model_ref: ref("model"),
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]
  end

  defp admin(data, tool) do
    [
      actor: :host,
      authorize: fn :host, :reconcile_tool, _ -> {:ok, "host"} end,
      record_id: data.record_id,
      revision: data.revision,
      operation_id: "reconcile",
      tool: tool
    ]
  end

  defp reconcile(store, call, opts),
    do: Continuation.reconcile_tool(store, call.id, call.deferral_id, opts)

  defp backend(backend) when backend in [:inline, :segmented] do
    table = "mcp_tasks_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    :ok = Store.Postgres.migrate(TestRepo, table)

    if backend == :segmented do
      for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
          do: TestRepo.query!(sql)
    end

    on_exit(fn ->
      for version <- [2, 1],
          sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: TestRepo.query!(sql)
    end)

    {Store.Postgres, {TestRepo, table: table, segments: backend == :segmented}}
  end

  defp backend(_) do
    start_supervised!({Store.ETS, name: __MODULE__})
    {Store.ETS, __MODULE__}
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}
end
