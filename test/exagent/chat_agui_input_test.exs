defmodule ExAgent.Chat.AGUI.InputTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Chat, Models.Test, Server, Store, Tool}
  alias ExAgent.Chat.{AGUI, Reader}
  alias ExAgent.Chat.AGUI.Input
  alias ExAgent.Continuation.{ApprovalRequest, DeferredCall}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Test.MCPInputFixture

  @wire %{"threadId" => "thread", "runId" => "next-attempt", "messages" => []}
  @binding %{thread_id: "thread", run_id: "next-attempt"}
  @scope %{id: "conversation", namespace: "tenant", record_id: "record", revision: 7}

  test "projects the last text message and only explicitly allowed application data" do
    request =
      Map.merge(@wire, %{
        "messages" => [
          %{"id" => "prior", "role" => "system", "content" => "unused transcript"},
          %{
            "id" => "new",
            "role" => "user",
            "content" => [
              %{"type" => "text", "text" => "Hello "},
              %{"type" => "text", "text" => "world"}
            ]
          }
        ],
        "state" => %{"headers" => %{"identity" => "peer"}, "theme" => "dark"},
        "forwardedProps" => %{"model" => "peer", "locale" => "es"},
        "context" => [
          %{"description" => "ui", "value" => "compact"},
          %{"description" => "identity", "value" => "peer"}
        ]
      })

    assert {:ok,
            %{
              message: %{id: "new", text: "Hello world"},
              commands: [],
              client: %{
                state: %{},
                forwarded_props: %{},
                context: []
              }
            }} = Input.decode(request, @binding)

    binding =
      Map.put(@binding, :allow, %{state: ["theme"], forwarded_props: ["locale"], context: ["ui"]})

    assert {:ok,
            %{
              client: %{
                state: %{"theme" => "dark"},
                forwarded_props: %{"locale" => "es"},
                context: [%{"description" => "ui", "value" => "compact"}]
              }
            }} = Input.decode(request, binding)

    for {key, value} <- [{"threadId", "other-thread"}, {"runId", "old-attempt"}] do
      assert {:error, :invalid_identity} = Input.decode(Map.put(request, key, value), @binding)
    end

    for last <- [
          %{"id" => "", "role" => "user", "content" => "Hello"},
          %{"id" => "new", "role" => "assistant", "content" => "Hello"},
          %{"id" => "new", "role" => "user", "content" => String.duplicate("a", 65_537)},
          %{"id" => "new", "role" => "user", "content" => <<255>>}
        ] do
      assert {:error, :invalid_message} =
               Input.decode(%{request | "messages" => [last]}, @binding)
    end

    assert {:error, :invalid_messages} =
             Input.decode(%{request | "messages" => List.duplicate(nil, 513)}, @binding)
  end

  test "binds a complete approval response set to the original revision and requests" do
    first = approval("approve")
    second = approval("deny")
    edit = %{"approved" => true, "editedArgs" => %{"count" => 2}}
    resolved = %{"interruptId" => first.approval_id, "status" => "resolved", "payload" => edit}
    cancelled = %{"interruptId" => second.approval_id, "status" => "cancelled"}
    request = Map.put(@wire, "resume", [resolved, cancelled])
    binding = Map.put(@binding, :resume, Map.put(@scope, :pending, [first, second]))

    assert {:ok,
            %{
              message: nil,
              commands: [
                {:decide, ^first, {:approve, [args: %{"count" => 2}]}},
                {:decide, ^second, :deny}
              ]
            }} = Input.decode(request, binding)

    for target <- [
          %{first | id: "other"},
          %{first | namespace: "other"},
          %{first | record_id: "other"},
          %{first | revision: first.revision - 1},
          %{first | decisions: [:approve, :deny]}
        ] do
      assert {:error, :invalid_resume} =
               Input.decode(request, put_in(binding.resume.pending, [target, second]))
    end

    for responses <- [
          [],
          [resolved],
          [resolved, resolved],
          [resolved, %{cancelled | "interruptId" => "unknown"}],
          [
            put_in(resolved["payload"]["editedArgs"]["count"], List.duplicate(0, 65_536)),
            cancelled
          ]
        ] do
      assert {:error, :invalid_resume} = Input.decode(%{request | "resume" => responses}, binding)
    end

    assert {:error, :invalid_resume} = Input.decode(request, @binding)
    assert {:error, :invalid_message} = Input.decode(%{request | "messages" => [nil]}, binding)
  end

  test "uses a host-owned frontend tool, confirms a C7 deferral and commits its receipt once" do
    frontend =
      Input.frontend_tool(
        name: "frontend",
        description: "Read current selection",
        parameters_json_schema: %{"type" => "object", "additionalProperties" => false}
      )

    wire_tool = %{
      "name" => frontend.name,
      "description" => "client description",
      "parameters" => %{}
    }

    message = %{"id" => "m", "role" => "user", "content" => "Read selection"}
    request = Map.merge(@wire, %{"messages" => [message], "tools" => [wire_tool]})
    binding = Map.put(@binding, :frontend_tools, [frontend])
    assert {:error, :invalid_frontend_tools} = Input.decode(request, @binding)

    assert {:error, :invalid_frontend_tools} =
             Input.decode(request, %{
               binding
               | frontend_tools: [
                   Tool.new(name: frontend.name, call: fn _, _ -> :never end)
                 ]
             })

    assert {:ok, %{tools: [^frontend], message: %{text: prompt}}} = Input.decode(request, binding)

    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "tenant")
    continuation = MCPInputFixture.options(store, :ephemeral, "conversation")[:continuation]
    continuation = Map.drop(continuation, [:id, :store])
    call = %ToolCall{tool_name: frontend.name, tool_call_id: "provider-id", args: %{}}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Done"]}, tools: [frontend])

    server =
      start_supervised!(
        {Server,
         agent: agent,
         agent_id: "conversation",
         namespace: "tenant",
         store: store,
         continuation: continuation}
      )

    assert {:ok, %{status: :paused, run_id: run_id}} = Server.chat(server, prompt)
    assert {:ok, [item]} = Server.pending(server)
    assert %DeferredCall{kind: :external, call_ref: ref, deferral_id: id} = item
    assert {:ok, chat, _} = Reader.history(server, Chat.new("tenant", "conversation"))
    assert chat.deferrals == [%{id: id, call_ref: ref, tool: frontend.name, kind: :external}]

    assert {:ok, details} = Server.continuation(server)

    binding =
      Map.put(
        binding,
        :resume,
        Map.merge(
          Map.take(details, [:id, :record_id, :revision]),
          %{namespace: "tenant", pending: [item]}
        )
      )

    result = %{"label" => "selection"}
    answer = %{"interruptId" => id, "status" => "resolved", "payload" => %{"result" => result}}
    input = Map.put(@wire, "resume", [answer])

    assert {:error, :invalid_resume} = Input.decode(input, %{binding | frontend_tools: []})

    assert {:error, :invalid_resume} =
             Input.decode(
               %{input | "resume" => [%{"interruptId" => id, "status" => "cancelled"}]},
               binding
             )

    assert {:ok, %{commands: [{:input, ^item, {:succeeded, ^result} = supplied}]}} =
             Input.decode(input, binding)

    opts = MCPInputFixture.reviewer(frontend)

    assert {:ok, %{continuation: reference, replayed: false}} =
             Server.supply_result(server, item, supplied, opts)

    assert {:ok, %{continuation: ^reference, replayed: true}} =
             Server.supply_result(server, item, supplied, opts)

    assert {:ok, %{output: "Done", run_id: ^run_id}} = Server.resume(server, reference)
    assert {:ok, %{deferrals: []}} = Reader.approvals(server, chat)
  end

  test "SSE transport encodes complete JSON frames and protocol headers" do
    assert {"content-type", "text/event-stream"} in AGUI.headers()
    assert AGUI.sse([]) == []
    events = [%{"type" => "CUSTOM", "name" => "exagent.input", "value" => %{"id" => "an\nid"}}]
    assert "data: " <> line = events |> AGUI.sse() |> IO.iodata_to_binary()
    assert [json, ""] = String.split(line, "\n\n")
    assert [Jason.decode!(json)] == events
  end

  defp approval(approval_id) do
    struct!(
      ApprovalRequest,
      Map.merge(@scope, %{
        approval_id: approval_id,
        payload_hash: "hash",
        operation_id: "op-" <> approval_id,
        run_id: "server-run",
        call_id: "call-" <> approval_id,
        tool_name: "check",
        args: %{"count" => 1},
        definition: %{"id" => "agent", "version" => "1"},
        decisions: [:approve, :deny, :edit]
      })
    )
  end
end
