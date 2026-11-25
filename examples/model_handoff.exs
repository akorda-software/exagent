# EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/model_handoff.exs
alias ExAgent.{Continuation, Handoff, Message, Permissions, Store}
alias ExAgent.Message.Part.ToolCall
alias ExAgent.Models.Test

specialist = ExAgent.new(model: %Test{label: "Specialist: I can help with your return."})

destination =
  Handoff.new(id: "returns", description: "Handle questions about returns.", agent: specialist)

call = %ToolCall{
  tool_name: "transfer_to_returns",
  tool_call_id: "fixture-transfer",
  args: %{"note" => "The customer is asking about a return."}
}

router =
  ExAgent.new(
    model: %Test{script: [Message.new_response([call], finish_reason: :tool_calls)]},
    handoffs: [destination]
  )

permissions = Permissions.new!(default: :deny, rules: [{"transfer_to_returns", :allow}])

elements =
  Enum.to_list(ExAgent.run_stream(router, "Can I return my order?", permissions: permissions))

{:run_handoff, %{to: "returns"}} = Enum.find(elements, &match?({:run_handoff, _}, &1))

{:result, %{output: output, handoff_target: "returns", request_count: 2, tool_calls: 1}} =
  List.last(elements)

IO.puts(output)

{:ok, store_owner} = Store.ETS.start_link(name: :handoff_example)
store = Store.scoped({Store.ETS, :handoff_example}, "returns")
binding = %{"id" => "returns-router", "version" => "1"}

continuation = %{
  store: store,
  id: "order-question",
  durability: :ephemeral,
  definition: binding,
  policy: binding,
  model_ref: binding,
  model_codec: %{
    dump: fn %Test{index: index} -> {:ok, %{"index" => index}} end,
    load: fn %Test{} = model, %{"index" => index} -> {:ok, %{model | index: index}} end
  },
  expires_at: nil,
  lease_ms: 30_000
}

approval = Permissions.new!(default: :deny, rules: [{"transfer_to_returns", :ask}])
opts = [continuation: continuation, permissions: approval]
{:ok, %{status: :paused}} = ExAgent.run(router, "Can I return my order?", opts)
{:ok, [request]} = Continuation.pending(store, continuation.id)

{:ok, %{continuation: reference}} =
  Continuation.decide(store, request, {:approve, args: %{"note" => "Confirm the return window."}},
    actor: :reviewer,
    authorize: fn :reviewer, :edit, _ -> {:ok, "returns-reviewer"} end,
    tool: Handoff.tool(destination)
  )

{:ok, %{output: ^output, handoff_target: "returns", request_count: 2, tool_calls: 1}} =
  ExAgent.resume(router, reference, opts)

GenServer.stop(store_owner)
