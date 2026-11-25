# EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/model_handoff.exs
alias ExAgent.{Handoff, Message, Permissions}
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
