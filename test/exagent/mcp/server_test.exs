defmodule ExAgent.MCP.ServerTest do
  use ExUnit.Case, async: true
  alias ExAgent.MCP.{Protocol, Server}
  alias ExAgent.{Permissions, Tool, UsageLimits}

  defmodule Prepare do
    use ExAgent.Capability
    @impl true
    def before_tool_call(_, call, ctx) do
      case call.args do
        %{"rewrite" => value} -> {:ok, %{call | args: %{"text" => value}}}
        %{"native" => value} -> {:ok, %{call | args: %{text: value}}}
        %{"blocked" => true} -> {:skip, {:deny, "Denied for #{ctx.deps}"}}
        _ -> {:ok, call}
      end
    end
  end

  defmodule BrokenAfter do
    use ExAgent.Capability
    def after_tool_call(_, _, _, _), do: {:error, :unavailable}
  end

  defmodule TransformResult do
    use ExAgent.Capability

    def after_tool_call(_, part, %{tool_name: "repair"}, _),
      do: {:ok, %{part | content: %{text: String.duplicate("ok", 150)}}}

    def after_tool_call(_, part, %{tool_name: "break"}, _),
      do: {:ok, %{part | content: %{"text" => %{"secret" => "private tool value"}}}}
  end

  @schema %{
    "type" => "object",
    "properties" => %{"text" => %{"type" => "string"}},
    "required" => ["text"]
  }
  @init %{
    "protocolVersion" => "2025-11-25",
    "clientInfo" => %{"name" => "test", "version" => "1"},
    "capabilities" => %{}
  }
  defp req(method, params \\ %{}, id \\ 1),
    do: %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

  defp note(method, params \\ %{}), do: req(method, params) |> Map.delete("id")

  defp handle(server, sid, message, actor \\ "alice"),
    do: Server.handle(server, sid, message, actor)

  defp ready(server) do
    {:ok, sid, %{"result" => _}} = handle(server, nil, req("initialize", @init))
    {:ok, ^sid, nil} = handle(server, sid, note("notifications/initialized"))
    sid
  end

  defp server(opts), do: start_supervised!({Server, Keyword.put_new(opts, :tools, [])})

  defp call(server, sid, name, args \\ %{}, id \\ 9) do
    {:ok, ^sid, response} =
      handle(server, sid, req("tools/call", %{"name" => name, "arguments" => args}, id))

    response
  end

  defp tool(name, fun, opts \\ []),
    do: Tool.new([name: name, takes_ctx: false, call: fun] ++ opts)

  @tag :tool_images
  test "exports text and ImageContent in order" do
    data = ExAgent.Test.Image.png_base64()

    parts = [
      %{"type" => "text", "text" => "label"},
      %{"type" => "image", "media_type" => "image/png", "data" => data}
    ]

    server =
      server(tools: [tool("image", fn _ -> {:content, parts} end, result_mode: :multimodal)])

    assert %{"result" => %{"isError" => false, "content" => [caption, image]}} =
             call(server, ready(server), "image")

    assert caption == hd(parts)
    assert image == %{"type" => "image", "mimeType" => "image/png", "data" => data}
  end

  test "tool guardrails block before the effect or withhold a confirmed result" do
    parent = self()

    guard =
      ExAgent.Guardrail.tool_input("no_secrets", fn call ->
        if call.args["text"] == "secret", do: {:tripwire, "pii"}, else: :ok
      end)

    leak =
      ExAgent.Guardrail.tool_output("no_leak", fn part ->
        if part.content == "LEAK", do: {:tripwire, nil}, else: :ok
      end)

    echo =
      tool(
        "echo",
        fn %{"text" => text} ->
          send(parent, {:effect, text})
          if text == "leak", do: "LEAK", else: text
        end,
        parameters_json_schema: @schema
      )

    server = server(tools: [echo], capabilities: [guard, leak, Prepare])
    sid = ready(server)

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => blocked}]}} =
             call(server, sid, "echo", %{"rewrite" => "secret"})

    assert blocked =~ "no_secrets"
    refute_received {:effect, _}

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => ^blocked}]}} =
             call(server, sid, "echo", %{"native" => "secret"})

    refute_received {:effect, _}

    assert %{"error" => %{"code" => -32603, "message" => withheld}} =
             call(server, sid, "echo", %{"text" => "leak"}, 10)

    assert withheld =~ "no_leak"
    assert_received {:effect, "leak"}

    assert %{"result" => %{"isError" => false}} = call(server, sid, "echo", %{"text" => "ok"}, 11)

    input = ExAgent.Guardrail.input("prompt", fn _ -> :ok end)

    assert_raise ArgumentError, ~r/tool_input/, fn ->
      Server.start_link(tools: [], capabilities: [input])
    end
  end

  test "negotiates the supported revision, requires initialized, bounds and binds sessions" do
    server = server(max_sessions: 1)

    assert {:ok, nil, %{"error" => %{"code" => -32602}}} =
             handle(server, nil, req("initialize", Map.delete(@init, "capabilities")))

    assert {:ok, nil, %{"error" => %{"code" => -32600}}} = handle(server, nil, [])
    assert {:error, :session_required} = handle(server, nil, req("tools/list"))

    assert {:ok, sid, %{"id" => "hello", "result" => result}} =
             handle(server, nil, req("initialize", @init, "hello"))

    assert {:ok, "2025-06-18"} = Protocol.initialize_result(result, ["2025-06-18"])
    assert %{"tools" => %{}} == result["capabilities"]
    assert {:error, :capacity} = handle(server, nil, req("initialize", @init))
    assert {:error, :unknown_session} = handle(server, sid, req("ping"), "bob")
    assert {:ok, ^sid, %{"error" => %{"code" => -32002}}} = handle(server, sid, req("tools/list"))
    assert {:ok, ^sid, %{"result" => %{}}} = handle(server, sid, req("ping"))
    assert {:ok, ^sid, nil} = handle(server, sid, note("notifications/initialized"))
    assert {:ok, ^sid, %{"result" => %{"tools" => []}}} = handle(server, sid, req("tools/list"))
    assert {:ok, ^sid, %{"error" => %{"code" => -32601}}} = handle(server, sid, req("unknown"))
    assert {:error, :unknown_session} = Server.close(server, sid, "bob")
    assert :ok = Server.close(server, sid, "alice")
    assert {:error, :unknown_session} = handle(server, sid, req("ping"))
    assert sid != ready(server)
  end

  test "handle and close return unavailable if the owner cannot receive the command" do
    dead = spawn(fn -> :ok end)
    monitor = Process.monitor(dead)
    assert_receive {:DOWN, ^monitor, :process, ^dead, _}

    for address <- [
          dead,
          self(),
          __MODULE__.MissingOwner,
          {:via, Registry, {__MODULE__.Absent, :mcp}}
        ] do
      assert {:error, :unavailable} = handle(address, nil, req("initialize", @init))
      assert {:error, :unavailable} = Server.close(address, "fixture", "alice")
    end
  end

  test "handle and close return unconfirmed when a dispatched command has no reply" do
    observer = self()
    message = req("initialize", @init)

    for {command, expected} <- [
          {&handle(&1, nil, message), {:message, nil, "alice", message, nil, nil}},
          {&Server.close(&1, "fixture", "alice"), {:close, "fixture", "alice"}}
        ] do
      owner =
        spawn(fn ->
          receive do
            {:"$gen_call", _, request} ->
              send(observer, {:dispatched, self(), request})
              exit(:noproc)
          end
        end)

      assert {:error, :result_unconfirmed} = command.(owner)
      assert_received {:dispatched, ^owner, ^expected}
    end
  end

  test "paginates, validates transformed arguments and structured results, and threads the actor" do
    parent = self()

    echo =
      Tool.new(
        name: "echo",
        parameters_json_schema: @schema,
        result_schema: @schema,
        call: fn ctx, args ->
          send(parent, {:effect, ctx.deps, args})
          args
        end
      )

    bad = tool("bad", fn _ -> %{"text" => 10} end, result_schema: @schema)
    server = server(tools: [echo, bad], capabilities: [Prepare], page_size: 1)
    sid = ready(server)

    assert {:ok, ^sid,
            %{
              "result" => %{
                "tools" => [%{"inputSchema" => @schema, "outputSchema" => @schema}],
                "nextCursor" => cursor
              }
            }} = handle(server, sid, req("tools/list"))

    assert {:ok, ^sid, %{"result" => %{"tools" => [%{"name" => "bad"}]} = last}} =
             handle(server, sid, req("tools/list", %{"cursor" => cursor}))

    refute Map.has_key?(last, "nextCursor")

    assert {:ok, ^sid, %{"error" => %{"code" => -32602}}} =
             handle(server, sid, req("tools/list", %{"cursor" => "bad"}))

    assert %{
             "result" => %{
               "structuredContent" => %{"text" => "ok"},
               "isError" => false,
               "content" => [%{"text" => json}]
             }
           } = call(server, sid, "echo", %{"rewrite" => "ok"})

    assert Jason.decode!(json) == %{"text" => "ok"}
    assert_received {:effect, "alice", %{"text" => "ok"}}
    assert %{"result" => %{"isError" => true}} = call(server, sid, "echo", %{"rewrite" => 42})

    assert %{"result" => %{"content" => [%{"text" => "Denied for alice"}]}} =
             call(server, sid, "echo", %{"blocked" => true})

    refute_received {:effect, _, _}

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => notice}]}} =
             call(server, sid, "bad")

    assert notice =~ "did not match its schema"
  end

  test "checks the transformed business value before publishing structured content" do
    server =
      server(
        tools: [
          tool("repair", fn _ -> %{"text" => 123} end, result_schema: @schema),
          tool("break", fn _ -> %{"text" => "valid"} end, result_schema: @schema)
        ],
        capabilities: [TransformResult, Tool.OutputLimit.new(max_bytes: 256)]
      )

    sid = ready(server)
    repaired = %{"text" => String.duplicate("ok", 150)}

    assert %{"result" => %{"isError" => false, "structuredContent" => ^repaired}} =
             call(server, sid, "repair")

    assert %{"result" => %{"isError" => true} = rejected} = call(server, sid, "break")
    refute Map.has_key?(rejected, "structuredContent")
    refute Jason.encode!(rejected) =~ "private tool value"
  end

  test "a tool requiring a continuation is refused before asking the MCP operator" do
    alias ExAgent.MCP.Server.Tools
    owner = self()
    tool = tool("external", fn _ -> send(owner, :ran) end, requires_deferral: true)
    {entries, _} = Tools.prepare!([tool], Permissions.new!(default: :ask))

    config = %{
      max_payload_bytes: 65_536,
      guardrails: [],
      capabilities: [],
      progress: nil,
      approval: fn _, _, _ ->
        send(owner, :asked)
        :allow
      end
    }

    assert {:ok, %{"isError" => true, "content" => [%{"text" => text}]}} =
             Tools.call(
               entries[tool.name],
               1,
               %{},
               :operator,
               config,
               System.monotonic_time(:millisecond) + 1000
             )

    assert text =~ "continuation"
    refute_received :asked
    refute_received :ran
  end

  test "correctable, protocol, approval, deferred and uncertain outcomes stay distinct" do
    parent = self()

    effect = fn _ ->
      send(parent, :ran)
      "allowed"
    end

    tools = [
      tool("ask", effect),
      tool("guard", effect, requires_approval: true),
      tool("external", effect, requires_deferral: true),
      tool("fail", fn _ -> {:tool_error, "change the value"} end),
      tool("defer", fn _ ->
        send(parent, :deferred)
        {:defer, %{}}
      end),
      tool("unknown", fn _ -> {:unknown, "private cause"} end)
    ]

    server = server(tools: tools, permissions: Permissions.new!(rules: [{"ask", :ask}]))
    sid = ready(server)

    for name <- ["ask", "guard"] do
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => msg}]}} =
               call(server, sid, name)

      assert msg =~ "approval"
    end

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => msg}]}} =
             call(server, sid, "external")

    assert msg =~ "continuation"
    refute_received :ran

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => "change the value"}]}} =
             call(server, sid, "fail")

    assert %{"error" => %{"code" => -32602}} = call(server, sid, "absent")
    assert %{"error" => %{"code" => -32004, "message" => msg}} = call(server, sid, "defer")
    assert msg =~ "Deferred"
    assert_received :deferred
    assert %{"error" => %{"code" => -32004, "message" => msg}} = call(server, sid, "unknown")
    refute msg =~ "private cause"
  end

  test "MCP applies argument rules after rewriting and validation" do
    owner = self()

    http =
      tool(
        "http",
        fn args ->
          send(owner, {:http, args})
          "ok"
        end,
        parameters_json_schema: @schema
      )

    policy =
      Permissions.new!(
        rules: [
          {"http", :deny},
          {"http", :allow, args: %{"text" => "GET"}},
          {"http", :ask, args: %{"text" => "POST"}}
        ]
      )

    server = server(tools: [http], permissions: policy, capabilities: [Prepare])
    sid = ready(server)

    assert %{"result" => %{"isError" => false}} =
             call(server, sid, "http", %{"native" => "GET"})

    assert_received {:http, %{text: "GET"}}

    for {arg, notice} <- [{"POST", "approval"}, {"DELETE", "denied"}, {1, "rejected"}] do
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => reason}]}} =
               call(server, sid, "http", %{"rewrite" => arg})

      assert reason =~ notice
    end

    refute_received {:http, _}
  end

  test "checks hard retention before an output hook and applies its soft limit" do
    parent = self()

    limit =
      Tool.OutputLimit.new(
        max_bytes: 256,
        on_truncate: fn _ ->
          send(parent, :truncated)
          nil
        end
      )

    server =
      server(
        tools: [tool("read", fn %{"n" => n} -> String.duplicate("x", n) end)],
        capabilities: [limit],
        max_payload_bytes: 1800
      )

    sid = ready(server)

    assert %{"result" => %{"content" => [%{"text" => text}]}} =
             call(server, sid, "read", %{"n" => 800})

    assert byte_size(text) <= 256
    assert_received :truncated
    assert %{"error" => %{"code" => -32603}} = call(server, sid, "read", %{"n" => 3000})
    refute_received :truncated
  end

  test "agent tool returns one-shot output and preserves a zero request budget" do
    parent = self()

    model = %ExAgent.Models.Test{
      script: [
        fn _, _ ->
          send(parent, :model)
          "answer"
        end
      ]
    }

    agent = ExAgent.new(model: model)
    blocked = ExAgent.new(model: model, usage_limits: %UsageLimits{request_limit: 0})

    server =
      server(
        tools: [
          Server.agent_tool(agent, name: "chat"),
          Server.agent_tool(blocked, name: "blocked")
        ]
      )

    sid = ready(server)

    assert %{"result" => %{"content" => [%{"text" => "answer"}]}} =
             call(server, sid, "chat", %{"prompt" => "hello"})

    assert_received :model

    assert %{"error" => %{"code" => -32603, "message" => "Execution stopped at its usage limit."}} =
             call(server, sid, "blocked", %{"prompt" => "hello"})

    refute_received :model
  end

  test "exports a JSON map agent's outputSchema and validated structuredContent" do
    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [~s({"text":"answer"})]},
        output: @schema,
        output_mode: :prompted
      )

    tool = Server.agent_tool(agent, name: "answer")
    assert tool.result_schema == @schema
    server = server(tools: [tool])
    sid = ready(server)

    assert {:ok, ^sid, %{"result" => %{"tools" => [%{"outputSchema" => @schema}]}}} =
             handle(server, sid, req("tools/list"))

    assert %{"result" => %{"structuredContent" => %{"text" => "answer"}}} =
             call(server, sid, "answer", %{"prompt" => "go"})

    refute Server.agent_tool(%{agent | output_validators: [fn _, _ -> {:ok, 7} end]},
             name: "number"
           ).result_schema
  end

  test "exports a structured agent's embedded schema without a Jason encoder" do
    alias ExAgent.Test.WeatherReport
    args = %{"city" => "Madrid", "temp_c" => 22}

    output = %ExAgent.Message.Part.ToolCall{
      tool_name: "final_result",
      args: args,
      tool_call_id: "answer"
    }

    model = %ExAgent.Models.Test{script: [{:tool_calls, [output]}]}
    agent = ExAgent.new(model: model, output: WeatherReport)

    tool =
      Server.agent_tool(agent,
        name: "weather",
        result_schema: ExAgent.OutputSchema.json_schema(WeatherReport)
      )

    server = server(tools: [tool])

    assert %{"result" => %{"structuredContent" => %{"city" => "Madrid", "temp_c" => 22.0}}} =
             call(server, ready(server), "weather", %{"prompt" => "report"})
  end

  test "cancel stops only its session's agent; timeout also terminates blocked model code" do
    parent = self()

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [
            fn _, _ ->
              send(parent, {:worker, self()})
              Process.sleep(:infinity)
            end
          ]
        }
      )

    server =
      server(
        tools: [
          Server.agent_tool(agent, name: "wait"),
          Server.agent_tool(agent, name: "deadline", timeout: 250)
        ],
        max_calls: 1
      )

    sid = ready(server)
    other = ready(server)
    task = Task.async(fn -> call(server, sid, "wait", %{"prompt" => "test"}, "w") end)
    assert_receive {:worker, pid}, 2000
    ref = Process.monitor(pid)

    assert {:ok, ^other, nil} =
             handle(server, other, note("notifications/cancelled", %{"requestId" => "w"}))

    assert Process.alive?(pid)
    assert %{"error" => %{"code" => -32000}} = call(server, other, "wait", %{"prompt" => "test"})

    assert %{"error" => %{"code" => -32600}} =
             call(server, sid, "wait", %{"prompt" => "test"}, "w")

    assert {:ok, ^sid, nil} =
             handle(server, sid, note("notifications/cancelled", %{"requestId" => "w"}))

    assert nil == Task.await(task)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2000
    next = Task.async(fn -> call(server, sid, "deadline", %{"prompt" => "test"}) end)
    assert_receive {:worker, pid}, 2000
    ref = Process.monitor(pid)
    assert %{"id" => 9, "error" => %{"code" => -32004, "message" => message}} = Task.await(next)
    assert message =~ "deadline"
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2000
  end

  test "absolute session expiry releases capacity" do
    server = server(session_ttl: 100, max_sessions: 1)
    sid = ready(server)
    Process.sleep(150)
    assert {:error, :unknown_session} = handle(server, sid, req("ping"))
    assert ready(server) != sid
  end

  test "discovery pages fit the full response envelope and preserve catalogue order" do
    tools =
      for n <- 1..9 do
        tool("t#{n}", fn _ -> "ok" end, description: String.duplicate("é", 90))
      end

    limit = 840
    server = server(tools: tools, max_payload_bytes: limit)
    sid = ready(server)
    id = String.duplicate("x", 50)

    pages =
      Stream.unfold(%{}, fn
        nil ->
          nil

        params ->
          {:ok, ^sid, %{"result" => result} = response} =
            handle(server, sid, req("tools/list", params, id))

          assert ExAgent.Retention.bytes(response) <= limit
          assert result["tools"] != []
          {result["tools"], if(cursor = result["nextCursor"], do: %{"cursor" => cursor})}
      end)
      |> Enum.to_list()

    assert length(pages) > 1
    assert Enum.map(List.flatten(pages), & &1["name"]) == Enum.map(tools, & &1.name)
  end

  test "an individually unpublishable descriptor fails during construction" do
    entry = tool("one", fn _ -> "ok" end, description: String.duplicate("a", 1000))

    assert_raise ArgumentError, ~r/max_payload_bytes/, fn ->
      Server.start_link(tools: [entry], max_payload_bytes: 1000)
    end
  end

  test "OTP diagnostics expose only counts while a request is pending" do
    owner = self()

    server =
      server(
        tools: [
          tool("wait", fn _ ->
            send(owner, :running)
            Process.sleep(:infinity)
          end)
        ]
      )

    sid = ready(server)
    task = Task.async(fn -> call(server, sid, "wait", %{}, "opaque-request") end)
    assert_receive :running, 2000
    rendered = inspect(:sys.get_status(server), limit: :infinity)
    for value <- [sid, "alice", "opaque-request"], do: refute(rendered =~ value)
    assert rendered =~ "active_calls: 1"

    assert %{message: :redacted, log: [], reason: :redacted} =
             Server.format_status(%{
               state: :sys.get_state(server),
               message: sid,
               reason: sid,
               log: [sid]
             })

    assert :ok = Server.close(server, sid, "alice")
    assert Task.await(task) == nil
  end

  test "rate admission counts successive calls per session and replenishes an elapsed window" do
    owner = self()

    server =
      server(
        tools: [
          tool("count", fn _ ->
            send(owner, :count)
            "ok"
          end)
        ],
        max_calls_per_minute: 1
      )

    sid = ready(server)
    assert %{"result" => _} = call(server, sid, "count")
    assert_received :count
    assert %{"error" => %{"code" => -32000}} = call(server, sid, "count")
    refute_received :count
    assert %{"result" => _} = call(server, ready(server), "count")

    :sys.replace_state(
      server,
      &put_in(&1.sessions[sid].window_end, System.monotonic_time(:millisecond))
    )

    assert %{"result" => _} = call(server, sid, "count")
    assert %{"error" => %{"code" => -32000}} = call(server, sid, "count")
  end

  for cause <- [:worker_loss, :expiry] do
    @cause cause
    test "#{cause} replies with the original id and an uncertain outcome" do
      owner = self()

      worker =
        tool("work", fn _ ->
          send(owner, {:running, self()})
          Process.sleep(:infinity)
        end)

      server = server(tools: [worker], session_ttl: 1000)

      sid = ready(server)
      task = Task.async(fn -> call(server, sid, "work", %{}, "in-flight") end)
      assert_receive {:running, pid}, 1500
      if @cause == :worker_loss, do: Process.exit(pid, :kill)
      assert %{"id" => "in-flight", "error" => %{"code" => -32004}} = Task.await(task)
    end
  end

  test "a correctable diagnostic is withheld if its post-tool hook fails" do
    entry = tool("check", fn _ -> {:retry, "private draft"} end)
    server = server(tools: [entry], capabilities: [BrokenAfter])

    assert %{"error" => %{"code" => -32603, "message" => msg}} =
             call(server, ready(server), "check")

    refute msg =~ "private draft"
  end

  test "invalid construction fails before a process starts" do
    for opts <- [
          [tools: [], max_calls: 0],
          [tools: [], max_calls_per_minute: 0],
          [tools: [], unknown: 1],
          [tools: [:bad]]
        ] do
      assert_raise ArgumentError, fn -> Server.start_link(opts) end
    end
  end

  test "a non-object result schema identifies the tool and requirement before startup" do
    scalar = tool("scalar_total", fn _ -> 42 end, result_schema: %{type: "integer"})
    assert {:ok, 42} = Tool.validate_result(scalar, 42)

    assert_raise ArgumentError, ~r/tool "scalar_total".*result_schema.*type "object"/, fn ->
      Server.start_link(tools: [scalar])
    end
  end
end
