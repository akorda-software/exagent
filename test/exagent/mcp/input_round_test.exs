defmodule ExAgent.MCP.InputRoundTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Chat, Continuation, Coordination, Event, Guardrail, Permissions, Store, Tool}
  alias ExAgent.Chat.{AGUI, InputForm, Reader}
  alias ExAgent.Chat.AGUI.Input, as: AGUIInput
  alias ExAgent.Continuation.{ApprovalRequest, DeferredCall}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.MCP.{Client, Modern, Server}
  alias ExAgent.Models.Test
  alias ExAgent.Server, as: AgentServer
  alias ExAgent.Test.{MCPInputFixture, MCPServerEndpoint}
  alias ExAgent.Test.MCPHTTPServer, as: Peer

  @version "2026-07-28"
  @caps "io.modelcontextprotocol/clientCapabilities"
  @token "test \nñ\0 + opaque==_"
  @schema %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "string"}},
    "required" => ["value"]
  }
  @child_ref %{"id" => "review-child", "version" => "1"}

  setup do
    peer = start_supervised!({Peer, owner: self()})
    start_supervised!({Store.ETS, name: __MODULE__})
    %{peer: peer}
  end

  for backend <- [:ets, :postgres, :segments] do
    @backend backend
    if backend != :ets, do: @tag(:postgres)

    test "a reviewed MCP child uses the root Chat inbox on #{backend}", %{peer: peer} do
      install_peer(peer, fn
        %{"id" => id, "params" => %{"inputResponses" => _}} -> tool_result(id)
        %{"id" => id} -> input_result(id, "first", %{"requestState" => @token})
      end)

      {store, durability} = store(@backend)
      {_client, tool} = client_tool(peer)
      child = MCPInputFixture.agent(tool)
      id = "delegated-input"
      config = MCPInputFixture.options(store, durability, id)[:continuation]
      policy = Permissions.new!(default: :allow, rules: [{"review", :ask}])
      {:ask, rule} = Permissions.match_rule(policy, "review", %{"value" => "review"})

      refs =
        config
        |> Map.take([:policy, :model_ref, :model_codec])
        |> Map.put(:definition, @child_ref)

      delegate =
        Coordination.delegation_tool(child,
          name: "delegate",
          continuation: refs,
          permissions: policy
        )

      invocation = %ToolCall{
        tool_name: "delegate",
        tool_call_id: "delegate",
        args: %{"prompt" => "go"}
      }

      root =
        ExAgent.new(
          model: %Test{script: [{:tool_calls, [invocation]}, "root done"]},
          tools: [delegate]
        )

      server_options = [
        agent: root,
        agent_id: id,
        namespace: store.namespace,
        store: store,
        continuation: Map.drop(config, [:id, :store])
      ]

      server = start_supervised!({AgentServer, server_options}, restart: :temporary)

      opts = [child_events: :all]
      assert {:ok, before, _} = Reader.history(server, Chat.new(store.namespace, id))
      assert {:ok, %{status: :paused, run_id: root_id}} = AgentServer.chat(server, "go", opts)

      assert {:ok,
              [
                %ApprovalRequest{
                  permission_rule: ^rule,
                  definition: @child_ref,
                  run_id: child_id,
                  delegation_path: path
                } = review
              ]} = AgentServer.pending(server)

      assert [
               %{
                 parent_run_id: ^root_id,
                 run_id: ^child_id,
                 tool_name: "delegate",
                 call_ref: delegation_ref
               }
             ] = path

      assert calls(peer) == []

      reviewer = fn :host,
                    :edit,
                    %{run_id: ^child_id, delegation_path: ^path, revision: revision} ->
        assert revision == review.revision
        {:ok, "reviewer"}
      end

      assert {:ok, %{continuation: approved}} =
               AgentServer.decide(server, review, {:approve, args: %{"value" => "edited"}},
                 actor: :host,
                 authorize: reviewer,
                 tool: tool
               )

      assert {:ok, review_events} = AgentServer.events_since(server, before.cursor)
      review_wire = encode_attempt(before, root_id, review_events.items)

      assert [%{"metadata" => %{"exagent" => %{"messageId" => message_id}}}] =
               List.last(review_wire)["outcome"]["interrupts"]

      assert {:ok, %{status: :paused, run_id: ^root_id}} =
               AgentServer.resume(server, approved, opts)

      assert {:ok,
              [
                %DeferredCall{run_id: ^child_id, definition: @child_ref, delegation_path: ^path} =
                  call
              ]} =
               AgentServer.pending(server)

      assert {:ok, view, _} = Reader.history(server, before)
      assert [%{id: ^child_id, parent_run_id: ^root_id, status: :paused}] = view.activities
      assert [%{delegation_path: ^path, id: iid, kind: :input}] = view.deferrals
      assert iid == call.deferral_id

      assert {:ok, input_events} = AgentServer.events_since(server, review_events.cursor)
      input_wire = encode_attempt(before, root_id, input_events.items)

      assert [
               %{
                 "reason" => "input_required",
                 "id" => ^iid,
                 "metadata" => %{
                   "exagent" => %{
                     "messageId" => ^message_id,
                     "delegationPath" => [%{"runId" => ^child_id}]
                   }
                 }
               }
             ] =
               List.last(input_wire)["outcome"]["interrupts"]

      refute Jason.encode!(input_wire) =~ "requestState"
      assert {:ok, forms} = InputForm.present(call, child)
      assert {:ok, answers} = InputForm.responses(call, forms, %{"0" => %{"0" => "given"}})

      :ok = GenServer.stop(server)
      server = start_supervised!({AgentServer, server_options}, id: :reopened)
      assert {:ok, reopened, _} = Reader.history(server, Chat.new(store.namespace, id))
      assert reopened.activities == view.activities
      assert reopened.deferrals == view.deferrals

      binding = %{
        thread_id: id,
        run_id: "resume",
        resume: %{
          id: id,
          namespace: store.namespace,
          record_id: call.record_id,
          revision: call.revision,
          pending: [call]
        }
      }

      input = %{
        "threadId" => id,
        "runId" => "resume",
        "messages" => [],
        "resume" => [%{"interruptId" => iid, "status" => "resolved", "payload" => answers}]
      }

      assert {:ok, %{commands: [{:input, ^call, {:input, ^answers}}]}} =
               AGUIInput.decode(input, binding)

      reviewer = fn :host, :supply_result, %{run_id: ^child_id, delegation_path: ^path} ->
        {:ok, "reviewer"}
      end

      assert {:ok, %{continuation: ready}} =
               AgentServer.supply_result(server, call, {:input, answers},
                 actor: :host,
                 authorize: reviewer,
                 tool: tool
               )

      assert {:ok, %{status: :succeeded, run_id: ^root_id, output: "root done"}} =
               AgentServer.resume(server, ready, opts)

      assert {:ok, resumed_events} = AgentServer.events_since(server, reopened.cursor)
      resumed_wire = encode_attempt(reopened, root_id, resumed_events.items)

      assert [%{"type" => "ACTIVITY_SNAPSHOT"}, %{"type" => "ACTIVITY_DELTA"}] =
               Enum.filter(resumed_wire, &(&1["messageId"] == message_id))

      assert [%{"type" => "TOOL_CALL_RESULT", "toolCallId" => ^delegation_ref}] =
               Enum.filter(resumed_wire, &(&1["type"] == "TOOL_CALL_RESULT"))

      assert [
               %{"params" => %{"arguments" => %{"value" => "edited"}} = initial},
               %{
                 "params" => %{
                   "arguments" => %{"value" => "edited"},
                   "requestState" => @token,
                   "inputResponses" => ^answers
                 }
               }
             ] = calls(peer)

      refute Map.has_key?(initial, "inputResponses")
      assert {:ok, []} = AgentServer.pending(server)
    end
  end

  defp encode_attempt(chat, run_id, envelopes) do
    {events, encoder} =
      Enum.flat_map_reduce(envelopes, AGUI.new(chat, run_id), fn envelope, encoder ->
        {encoder, events} = AGUI.push(encoder, envelope)
        {events, encoder}
      end)

    assert AGUI.finished?(encoder)
    events
  end

  for backend <- [:ets, :postgres, :segments] do
    @backend backend
    if backend != :ets, do: @tag(:postgres)

    test "binds confirmed input rounds and resumes a fresh client on #{backend}", %{peer: peer} do
      install_peer(peer, fn
        %{"id" => id, "params" => %{"inputResponses" => %{"more" => _}}} ->
          tool_result(id)

        %{"id" => id, "params" => %{"inputResponses" => _}} ->
          input_result(id, "more")

        %{"id" => id} ->
          input_result(id, "first", %{"requestState" => @token})
      end)

      {store, durability} = store(@backend)
      opts = MCPInputFixture.options(store, durability, "round-trip")
      {client, tool} = client_tool(peer)
      assert tool.execution_binding["protocol_version"] == @version

      assert {:ok, %{status: :paused}} = ExAgent.run(MCPInputFixture.agent(tool), "go", opts)

      assert {:ok, [%DeferredCall{kind: :input, meta: meta} = first]} =
               Continuation.pending(store, "round-trip")

      assert %{
               "inputRequests" => %{"first" => %{"method" => "elicitation/create"}},
               "requestState" => @token
             } = meta

      refute inspect(first) =~ "requestState"

      assert {:ok, %{effects: [%{state: :confirmed, status: :deferred, phase: :deferred}]}} =
               tool_effects(store, "round-trip")

      for status <- [:succeeded, :failed] do
        assert {:error, :mcp_input_required} =
                 Continuation.supply_result(
                   store,
                   first,
                   {status, "host result"},
                   MCPInputFixture.reviewer(tool)
                 )
      end

      assert {:ok, [still_pending]} = Continuation.pending(store, "round-trip")
      assert %{still_pending | operation_id: first.operation_id} == first

      assert {:error, :invalid_mcp_input} =
               Continuation.supply_result(
                 store,
                 first,
                 {:input, %{"wrong" => %{"action" => "cancel"}}},
                 MCPInputFixture.reviewer(tool)
               )

      assert {:error, :invalid_mcp_input} =
               Continuation.supply_result(
                 store,
                 first,
                 {:input, MCPInputFixture.accept("first", "value", 5)},
                 MCPInputFixture.reviewer(tool)
               )

      answer = MCPInputFixture.accept("first", "value", "given")

      assert {:ok, %{status: :approved, replayed: false, continuation: ref}} =
               supply(store, first, answer, tool)

      assert {:ok, %{replayed: true, continuation: ^ref}} = supply(store, first, answer, tool)
      assert length(calls(peer)) == 1

      assert :ok = Client.close(client)
      {_restarted, tool} = client_tool(peer)
      agent = MCPInputFixture.agent(tool)
      assert {:ok, %{status: :paused}} = ExAgent.resume(agent, ref, opts)

      assert {:ok, [%DeferredCall{kind: :input, meta: %{"round" => 2} = meta} = second]} =
               Continuation.pending(store, "round-trip")

      refute Map.has_key?(meta, "requestState")
      assert first.deferral_id != second.deferral_id
      assert second.call_ref == first.call_ref
      assert {:ok, %{effects: effects}} = tool_effects(store, "round-trip")
      assert Enum.count(effects, &match?(%{state: :confirmed, status: :deferred}, &1)) == 2

      answer2 = %{"more" => %{"action" => "decline"}}

      assert {:ok, %{status: :approved, continuation: ref2}} =
               supply(store, second, answer2, tool)

      assert {:ok, %{status: :succeeded, output: "done"}} = ExAgent.resume(agent, ref2, opts)
      assert {:error, _} = ExAgent.resume(agent, ref2, opts)

      assert [one, two, three] = calls(peer)
      assert Enum.uniq([one["id"], two["id"], three["id"]]) == [one["id"], two["id"], three["id"]]

      for call <- [one, two, three] do
        assert call["params"]["name"] == "review"
        assert call["params"]["arguments"] == %{"value" => "review"}
        assert get_in(call, ["params", "_meta", @caps]) == %{"elicitation" => %{"form" => %{}}}
      end

      assert two["params"]["inputResponses"] == answer
      assert two["params"]["requestState"] == @token
      assert three["params"]["inputResponses"] == answer2
      refute Map.has_key?(three["params"], "requestState")
      assert {:ok, %{effects: effects, status: :completed}} = tool_effects(store, "round-trip")
      assert Enum.sort(Enum.map(effects, & &1.status)) == [:deferred, :deferred, :succeeded]
    end

    if backend != :ets, do: @tag(:postgres)

    test "consumes a signed approval once across Plug replicas on #{backend}" do
      {store, _} = store(@backend)
      [first, second] = approval_replicas(store)
      args = %{"value" => "review"}

      assert {400,
              %{
                "error" => %{
                  "code" => -32021,
                  "data" => %{"requiredCapabilities" => %{"elicitation" => %{"form" => %{}}}}
                }
              }} =
               post(first, 1, args, %{}, "Alice", %{"url" => %{}})

      assert {200,
              %{
                "result" => %{
                  "resultType" => "input_required",
                  "requestState" => token,
                  "inputRequests" => %{"approve" => _}
                }
              }} =
               post(first, 1, args)

      refute_received {:invoked, _, _}

      responses = MCPInputFixture.accept("approve", "approve", true)
      input = %{"inputResponses" => responses, "requestState" => token}

      for {id, supplied, actor, params} <- [
            {1, args, "Alice", input},
            {2, args, "Bob", input},
            {2, %{"value" => "changed"}, "Alice", input},
            {2, args, "Alice", %{input | "requestState" => "x" <> token}},
            {2, args, "Alice", Map.delete(input, "requestState")}
          ] do
        assert {400, %{"error" => %{"code" => -32602}}} =
                 post(second, id, supplied, params, actor)
      end

      assert {200, %{"result" => %{"resultType" => "input_required", "requestState" => ^token}}} =
               post(second, 3, args, %{"requestState" => token})

      refute_received {:invoked, _, _}

      results =
        Task.await_many([
          Task.async(fn -> post(first, 4, args, input) end),
          Task.async(fn -> post(second, 5, args, input) end)
        ])

      assert Enum.sort(Enum.map(results, &elem(&1, 0))) == [200, 400]

      assert Enum.any?(
               results,
               &match?(
                 {200, %{"result" => %{"resultType" => "complete", "isError" => false}}},
                 &1
               )
             )

      assert_received {:invoked, "Alice", ^args}
      refute_received {:invoked, _, _}
      assert {400, %{"error" => %{"code" => -32602}}} = post(first, 6, args, input)

      assert {200, %{"result" => %{"requestState" => next}}} = post(second, 7, args)

      assert {200, %{"result" => %{"isError" => true}}} =
               post(first, 8, args, %{
                 "requestState" => next,
                 "inputResponses" => %{"approve" => %{"action" => "decline"}}
               })

      assert {400, %{"error" => %{"code" => -32602}}} =
               post(second, 9, args, %{input | "requestState" => next})

      refute_received {:invoked, _, _}
    end
  end

  for backend <- [:ets, :postgres] do
    @backend backend
    if backend == :postgres, do: @tag(:postgres)

    test "approval receipt capacity is isolated by principal across replicas on #{backend}" do
      {store, _} = store(@backend)
      [first, second] = approval_replicas(store)
      args = %{"value" => "review"}
      allow = MCPInputFixture.accept("approve", "approve", true)
      decline = %{"approve" => %{"action" => "decline"}}

      consumed = approval_answer(first, args, "Mallory", allow)

      assert {200, %{"result" => %{"isError" => false}}} =
               post(second, "allow-1", args, consumed, "Mallory")

      for n <- 2..256 do
        answer = approval_answer(first, args, "Mallory", decline)

        assert {200, %{"result" => %{"isError" => true}}} =
                 post(second, n, args, answer, "Mallory")
      end

      alice = approval_answer(second, args, "Alice", allow)

      assert {200, %{"result" => %{"isError" => false}}} =
               post(first, "allow-alice", args, alice, "Alice")

      excess = approval_answer(second, args, "Mallory", allow)

      assert {400,
              %{
                "error" => %{
                  "code" => -32040,
                  "data" => %{"scope" => "principal", "retryable" => true}
                }
              }} = post(first, "excess", args, excess, "Mallory")

      assert {400, %{"error" => %{"code" => -32602}}} =
               post(second, "replay", args, consumed, "Mallory")

      assert_received {:invoked, "Mallory", ^args}
      assert_received {:invoked, "Alice", ^args}
      refute_received {:invoked, _, _}
    end
  end

  test "approval receipts also have a shared endpoint ceiling" do
    {store, _} = store(:ets)
    [first, second] = approval_replicas(store)
    args = %{"value" => "review"}
    decline = %{"approve" => %{"action" => "decline"}}

    for actor <- ["Alice", "Bob", "Carol", "Dave"], n <- 1..256 do
      answer = approval_answer(first, args, actor, decline)
      assert {200, %{"result" => %{"isError" => true}}} = post(second, n, args, answer, actor)
    end

    answer = approval_answer(first, args, "Eve", decline)

    assert {400,
            %{
              "error" => %{
                "code" => -32040,
                "data" => %{"scope" => "endpoint", "retryable" => true}
              }
            }} = post(second, "full", args, answer, "Eve")

    refute_received {:invoked, _, _}
  end

  test "a capacity response is a confirmed rejection on the negotiated client", %{peer: peer} do
    install_peer(peer, fn %{"id" => id} ->
      rpc_error(id, -32040, %{"scope" => "principal", "retryable" => true})
    end)

    {client, _tool} = client_tool(peer)

    assert {:error, {:jsonrpc_error, -32040}} =
             Client.call_tool(client, "review", %{"value" => "review"})

    assert [_call] = calls(peer)
  end

  test "a host can settle an MCP input round as denied or not executed", %{peer: peer} do
    install_peer(peer, fn %{"id" => id} -> input_result(id, "first") end)
    {store, durability} = store(:ets)
    {_client, tool} = client_tool(peer)
    agent = MCPInputFixture.agent(tool)

    for status <- [:denied, :not_executed] do
      id = Atom.to_string(status)
      opts = MCPInputFixture.options(store, durability, id)
      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)
      assert {:ok, [item]} = Continuation.pending(store, id)

      assert {:ok, %{status: :approved, continuation: ref}} =
               Continuation.supply_result(
                 store,
                 item,
                 {status, "host declined"},
                 MCPInputFixture.reviewer(tool)
               )

      assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, ref, opts)
      assert {:ok, %{effects: [%{status: ^status}]}} = tool_effects(store, id)
    end

    assert length(calls(peer)) == 2
  end

  test "Chat exposes only the input identifiers and AG-UI can commit the authorized form",
       %{peer: peer} do
    install_peer(peer, fn
      %{"id" => id, "params" => %{"inputResponses" => _}} -> tool_result(id)
      %{"id" => id} -> input_result(id, "first", %{"requestState" => @token})
    end)

    {store, durability} = store(:ets)
    {_client, tool} = client_tool(peer)
    agent = MCPInputFixture.agent(tool)
    id = "ui-round"

    continuation =
      store |> MCPInputFixture.options(durability, id) |> Keyword.fetch!(:continuation)

    continuation = Map.drop(continuation, [:id, :store])

    server =
      start_supervised!(
        {AgentServer,
         agent: agent,
         agent_id: id,
         namespace: store.namespace,
         store: store,
         continuation: continuation}
      )

    assert {:ok, before, _} = Reader.history(server, Chat.new(store.namespace, id))
    assert {:ok, %{status: :paused, run_id: root_run_id}} = AgentServer.chat(server, "go")
    assert {:ok, [call]} = AgentServer.pending(server)
    %{deferral_id: deferral_id, call_ref: call_ref} = call

    assert {:ok, view, _} = Reader.history(server, before)

    assert view.deferrals == [
             %{id: deferral_id, call_ref: call_ref, tool: "review", kind: :input}
           ]

    assert %{deferrals: []} = Chat.put_controls(view, [], [%{call | namespace: "another"}], nil)

    assert {:ok, batch} = AgentServer.events_since(server, before.cursor)

    assert %Event{
             payload: %{pending: [%{kind: :deferred, deferral_kind: :input, id: ^deferral_id}]}
           } =
             Enum.find(batch.items, &(&1.type == :approval_requested))

    {events, encoder} =
      Enum.flat_map_reduce(
        batch.items,
        AGUI.new(before, root_run_id, thread_id: id, run_id: "initial"),
        fn event, encoder ->
          {encoder, events} = AGUI.push(encoder, event)
          {events, encoder}
        end
      )

    assert AGUI.finished?(encoder)

    assert List.last(events)["outcome"]["interrupts"] == [
             %{"id" => deferral_id, "reason" => "input_required", "toolCallId" => call_ref}
           ]

    assert [
             %{
               "type" => "CUSTOM",
               "name" => "exagent.input",
               "value" => %{
                 "items" => [%{"id" => ^deferral_id, "callRef" => ^call_ref, "tool" => "review"}]
               }
             }
           ] = Enum.filter(events, &(&1["type"] == "CUSTOM"))

    wire = events |> AGUI.sse() |> IO.iodata_to_binary()
    refute wire =~ "requestState"
    refute wire =~ "Please review"

    assert {:ok, [%{message: "Please review"}] = forms} = InputForm.present(call, agent)

    assert {:error, :invalid_mcp_input} =
             InputForm.responses(call, forms, %{"0" => %{"1" => "unknown"}})

    assert {:error, :invalid_mcp_input} =
             InputForm.responses(call, [%{id: "first", fields: nil}], %{"0" => %{}})

    assert {:ok, answers} = InputForm.responses(call, forms, %{"0" => %{"0" => "given"}})
    assert answers == MCPInputFixture.accept("first", "value", "given")

    guard =
      Guardrail.tool_output("forms", fn
        %{content: %{"inputRequests" => _} = content} ->
          refute Map.has_key?(content, "requestState")
          {:tripwire, "withheld"}
      end)

    assert {:error, :input_form_withheld} =
             InputForm.present(call, %{agent | capabilities: [guard]})

    assert {:ok, details} = AgentServer.continuation(server)

    scope =
      details
      |> Map.take([:id, :record_id, :revision])
      |> Map.merge(%{namespace: store.namespace, pending: [call]})

    binding = %{thread_id: id, run_id: "next", resume: scope}

    input = %{
      "threadId" => id,
      "runId" => "next",
      "messages" => [],
      "resume" => [
        %{"interruptId" => deferral_id, "status" => "resolved", "payload" => answers}
      ]
    }

    assert {:ok, %{commands: [{:input, ^call, {:input, ^answers}}]}} =
             AGUIInput.decode(input, binding)

    assert {:ok, %{continuation: reference}} =
             AgentServer.supply_result(
               server,
               call,
               {:input, answers},
               MCPInputFixture.reviewer(tool)
             )

    assert {:ok, %{status: :succeeded, run_id: ^root_run_id}} =
             AgentServer.resume(server, reference)

    assert [_, %{"params" => %{"inputResponses" => ^answers, "requestState" => @token}}] =
             calls(peer)
  end

  test "a volatile tool advances confirmed rounds in its own worker", %{peer: peer} do
    install_peer(peer, fn
      %{"id" => id, "params" => %{"inputResponses" => %{"more" => _}}} -> tool_result(id)
      %{"id" => id, "params" => %{"inputResponses" => _}} -> input_result(id, "more")
      %{"id" => id} -> input_result(id, "first", %{"requestState" => @token})
    end)

    start_supervised!({Finch, name: __MODULE__.Finch})

    {:ok, client} =
      Client.start_link(transport: :streamable_http, url: Peer.url(peer), finch: __MODULE__.Finch)

    {:ok, [tool]} = Client.tools(client)
    refute is_map(tool.execution_binding)
    agent = MCPInputFixture.agent(tool)
    parent = self()

    on_input = fn %{tool: "review", call_ref: ref, forms: [%{id: id}]} = form ->
      send(parent, {:input_worker, self(), ref, id, form})
      {:ok, MCPInputFixture.accept(id, "value", "reviewed")}
    end

    assert {:ok, %{status: :succeeded, output: "done"}} =
             ExAgent.run(agent, "go", on_input: on_input)

    assert_received {:input_worker, worker, ref, "first", form}
    assert_received {:input_worker, ^worker, ^ref, "more", _}
    refute Map.has_key?(form, :request_state)
    assert [first, next, last] = calls(peer)

    assert Enum.uniq([first["id"], next["id"], last["id"]]) == [
             first["id"],
             next["id"],
             last["id"]
           ]

    assert next["params"]["requestState"] == @token

    assert next["params"]["inputResponses"] ==
             MCPInputFixture.accept("first", "value", "reviewed")

    assert last["params"]["inputResponses"] == MCPInputFixture.accept("more", "value", "reviewed")
  end

  test "a volatile callback veto, invalid answer or disconnected resend never repeats a round",
       %{peer: peer} do
    install_peer(peer, fn
      %{"params" => %{"inputResponses" => _}} -> :disconnect
      %{"id" => id} -> input_result(id, "first")
    end)

    {_client, tool} = client_tool(peer)
    agent = MCPInputFixture.agent(tool)

    guard =
      Guardrail.tool_output("input-policy", fn
        %{status: :deferred} -> {:tripwire, "denied"}
        _ -> :ok
      end)

    parent = self()
    observe = fn _ -> send(parent, :presented) end

    assert {:error,
            %ExAgent.RunError{
              reason: {:guardrail_tripped, "input-policy", :tool_output, "denied"}
            }} =
             ExAgent.run(%{agent | capabilities: [guard]}, "go", on_input: observe)

    refute_received :presented

    assert {:error, %ExAgent.RunError{reason: :invalid_mcp_input}} =
             ExAgent.run(agent, "go", on_input: fn _ -> {:ok, %{"unexpected" => %{}}} end)

    assert {:error, %ExAgent.RunError{} = error} =
             ExAgent.run(agent, "go",
               on_input: fn _ ->
                 {:ok, MCPInputFixture.accept("first", "value", "one attempt")}
               end
             )

    assert ExAgent.RunError.unconfirmed_effect?(error)
    assert [_, _, _, resend] = calls(peer)

    assert resend["params"]["inputResponses"] ==
             MCPInputFixture.accept("first", "value", "one attempt")

    assert_raise ArgumentError, ~r/on_input/, fn ->
      {store, durability} = store(:ets)
      opts = MCPInputFixture.options(store, durability, "invalid-callback")
      ExAgent.run(agent, "go", [on_input: observe] ++ opts)
    end
  end

  test "only a disconnected resend goes uncertain and its confirmed predecessor stays in the journal",
       %{peer: peer} do
    install_peer(peer, fn
      %{"params" => %{"inputResponses" => _}} -> :disconnect
      %{"id" => id} -> input_result(id, "first")
    end)

    {store, durability} = store(:ets)
    {_client, tool} = client_tool(peer)
    agent = MCPInputFixture.agent(tool)
    opts = MCPInputFixture.options(store, durability, "lost-ack")

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)
    assert {:ok, [item]} = Continuation.pending(store, "lost-ack")

    assert {:ok, %{continuation: ref}} =
             supply(
               store,
               item,
               %{"first" => %{"action" => "accept", "content" => %{"value" => "ok"}}},
               tool
             )

    assert {:error, %ExAgent.RunError{}} = ExAgent.resume(agent, ref, opts)

    assert {:ok, %{status: :uncertain, retryable_effects: [], effects: effects}} =
             tool_effects(store, "lost-ack")

    assert [%{state: :confirmed, status: :deferred, effect_id: prior}] =
             Enum.filter(effects, &(&1.status == :deferred))

    assert prior == item.deferral_id
    assert Enum.count(effects, &(&1.status == :unknown)) == 1
    assert {:error, _} = ExAgent.resume(agent, ref, opts)
    assert length(calls(peer)) == 2
  end

  test "only attempts initialize on evidence of an older HTTP peer", %{peer: peer} do
    legacy = start_supervised!({Server, tools: [MCPServerEndpoint.echo()]}, id: :legacy)
    Peer.handler(peer, MCPServerEndpoint.handler(legacy))
    {client, tool} = client_tool(peer)
    assert tool.execution_binding["protocol_version"] == "2025-06-18"

    assert Enum.map(Peer.journal(peer), & &1.json["method"]) ==
             ~w(server/discover initialize notifications/initialized tools/list)

    assert [discover, initialize, initialized, list] = Peer.journal(peer)
    assert discover.json["id"] != initialize.json["id"]
    assert initialized.headers["mcp-protocol-version"] == "2025-06-18"
    assert list.headers["mcp-session-id"]
    assert :ok = Client.close(client)
  end

  test "uses an advertised legacy revision and rejects authorization and modern routing failures",
       %{peer: peer} do
    Peer.handler(peer, fn
      %{json: %{"method" => "server/discover", "id" => id}} ->
        rpc_error(id, -32022, %{"supported" => ["2025-03-26", "2025-11-25"]})

      %{json: %{"method" => "initialize", "id" => id}} ->
        Peer.json(id, ExAgent.Test.MCPInitialize.result(%{"protocolVersion" => "2025-11-25"}))

      req ->
        Peer.normal(req)
    end)

    {client, tool} = client_tool(peer)
    assert tool.execution_binding["protocol_version"] == "2025-11-25"
    assert [_, init, _, _] = Peer.journal(peer)
    assert init.json["params"]["protocolVersion"] == "2025-11-25"
    assert :ok = Client.close(client)

    for {response, error} <- [
          {fn _ -> {403, [], ""} end, :forbidden},
          {fn id -> rpc_error(id, -32020, %{}) end, {:jsonrpc_error, -32020}},
          {fn id -> rpc_error(id, -32022, %{"supported" => ["2030-01-01"]}) end,
           :unsupported_protocol_version},
          {fn _ -> {503, [], ""} end, {:http_status, 503}}
        ] do
      count = length(Peer.journal(peer))
      Peer.handler(peer, fn req -> response.(req.json["id"]) end)
      assert {:error, ^error} = start_client(peer)
      assert [%{json: %{"method" => "server/discover"}}] = Enum.drop(Peer.journal(peer), count)
    end
  end

  defp install_peer(peer, call) do
    Peer.handler(peer, fn
      %{json: %{"method" => "server/discover", "id" => id}} ->
        Peer.json(
          id,
          Modern.result(%{"supportedVersions" => [@version], "capabilities" => %{"tools" => %{}}})
        )

      %{json: %{"method" => "tools/list", "id" => id}} ->
        Peer.json(
          id,
          Modern.result(%{"tools" => [%{"name" => "review", "inputSchema" => @schema}]})
        )

      %{json: %{"method" => "tools/call"} = request} ->
        call.(request)
    end)
  end

  defp input_result(id, key, params \\ %{}) do
    Peer.json(
      id,
      Modern.result(
        Map.merge(
          params,
          %{
            "resultType" => "input_required",
            "inputRequests" => %{
              key => %{
                "method" => "elicitation/create",
                "params" => %{"message" => "Please review", "requestedSchema" => @schema}
              }
            }
          }
        )
      )
    )
  end

  defp tool_result(id),
    do: Peer.json(id, Modern.result(%{"content" => [%{"type" => "text", "text" => "ok"}]}))

  defp rpc_error(id, code, data),
    do:
      {400, [{"content-type", "application/json"}],
       Jason.encode!(%{
         "jsonrpc" => "2.0",
         "id" => id,
         "error" => %{"code" => code, "message" => "fixture", "data" => data}
       })}

  defp approval_replicas(store) do
    parent = self()

    tool =
      Tool.new(
        name: "review",
        requires_approval: true,
        parameters_json_schema: @schema,
        call: fn ctx, args ->
          send(parent, {:invoked, ctx.deps, args})
          "approved"
        end
      )

    opts = [
      tools: [tool],
      mrtr_approval: [store: store, id: "approval-endpoint", key: :crypto.strong_rand_bytes(32)]
    ]

    for replica <- [:first, :second] do
      server = start_supervised!({Server, opts}, id: replica)

      Server.Plug.init(
        server: server,
        protocol_version: @version,
        authorize: fn conn -> {:ok, hd(Plug.Conn.get_req_header(conn, "x-actor"))} end
      )
    end
  end

  defp approval_answer(config, args, actor, responses) do
    assert {200, %{"result" => %{"requestState" => token}}} =
             post(config, "open", args, %{}, actor)

    %{"requestState" => token, "inputResponses" => responses}
  end

  defp post(config, id, args, input \\ %{}, actor \\ "Alice", caps \\ %{"form" => %{}}) do
    params = Map.merge(%{"name" => "review", "arguments" => args}, input)
    params = Modern.request_params(params, false, true)
    params = put_in(params, ["_meta", @caps, "elicitation"], caps)
    request = %{"jsonrpc" => "2.0", "id" => id, "method" => "tools/call", "params" => params}

    conn = Plug.Test.conn("POST", "/mcp", Jason.encode!(request))

    headers = [
      {"content-type", "application/json"},
      {"accept", "application/json, text/event-stream"},
      {"mcp-protocol-version", @version},
      {"mcp-method", "tools/call"},
      {"mcp-name", "review"},
      {"x-actor", actor}
    ]

    conn =
      Enum.reduce(headers, conn, fn {key, value}, conn ->
        Plug.Conn.put_req_header(conn, key, value)
      end)

    conn = Server.Plug.call(conn, config)
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp store(:ets), do: {Store.scoped({Store.ETS, __MODULE__}, "mcp-input"), :ephemeral}

  defp store(:postgres) do
    namespace = ExAgent.Run.new_id("mcp-input")
    {Store.scoped({Store.Postgres, ExAgent.TestRepo}, namespace), :durable}
  end

  defp store(:segments) do
    repo = ExAgent.TestRepo
    table = ExAgent.Run.new_id("mcp_input") |> String.replace("-", "_")
    :ok = Store.Postgres.migrate(repo, table)

    for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
        do: repo.query!(sql, [], log: false)

    on_exit(fn ->
      repo.query!(~s(TRUNCATE TABLE "#{table}"), [], log: false)

      for version <- [6, 5, 4, 3, 2, 1],
          sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: repo.query!(sql, [], log: false)
    end)

    {Store.scoped({Store.Postgres, {repo, table: table, segments: true}}, "mcp-input"), :durable}
  end

  defp start_client(peer) do
    binding = MCPInputFixture.binding()

    Client.start_link(
      transport: :streamable_http,
      url: Peer.url(peer),
      continuation_binding: binding,
      headers_provider: fn _ -> {:ok, binding.principal, []} end
    )
  end

  defp client_tool(peer) do
    {:ok, client} = start_client(peer)
    {:ok, [tool]} = Client.tools(client)
    {client, tool}
  end

  defp supply(store, call, responses, tool),
    do:
      Continuation.supply_result(store, call, {:input, responses}, MCPInputFixture.reviewer(tool))

  defp calls(peer),
    do: for(%{json: %{"method" => "tools/call"} = call} <- Peer.journal(peer), do: call)

  defp tool_effects(store, id) do
    {:ok, result} = Continuation.get(store, id)
    {:ok, Map.update!(result, :effects, &Enum.filter(&1, fn effect -> effect.kind == :tool end))}
  end
end
