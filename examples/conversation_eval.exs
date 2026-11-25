# EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/conversation_eval.exs
alias ExAgent.{Continuation, Eval, Message, Store, Tool}
alias ExAgent.Message.Part
alias ExAgent.Models.Test

store = Store.scoped(:ets, "conversation-eval")
effects = :ets.new(:published_notes, [:public, :duplicate_bag])
ref = %{"id" => "synthetic-notes", "version" => "1"}

config = %{
  store: store,
  durability: :ephemeral,
  definition: ref,
  policy: ref,
  model_ref: ref,
  lease_ms: 30_000,
  expires_at: nil,
  model_codec: %{
    dump: fn model -> {:ok, %{"index" => model.index}} end,
    load: fn model, %{"index" => i} -> {:ok, %{model | index: i}} end
  }
}

publish =
  Tool.new(
    name: "publish",
    requires_approval: true,
    parameters_json_schema: %{
      "type" => "object",
      "properties" => %{"title" => %{"type" => "string"}},
      "required" => ["title"]
    },
    call: fn ctx, %{"title" => title} ->
      :ets.insert(effects, {ctx.run_id, title})
      "Published " <> title
    end
  )

model = %Test{
  script: [
    "Draft saved.",
    fn messages, _ ->
      ["Draft Red.", "Correction: publish Blue."] =
        for %Part.User{content: text} <- Message.parts(messages), do: text

      {:tool_calls,
       [%Part.ToolCall{tool_name: "publish", tool_call_id: "note", args: %{"title" => "Blue"}}]}
    end,
    fn messages, _ ->
      [%Part.ToolReturn{content: receipt, status: :succeeded}] =
        for %Part.ToolReturn{} = part <- Message.parts(messages), do: part

      receipt
    end
  ]
}

reviewer = [
  actor: :tester,
  authorize: fn :tester, :approve, %{tool_name: "publish", args: %{"title" => "Blue"}} ->
    {:ok, "tester"}
  end
]

scenario =
  Eval.Scenario.new(
    ["Draft Red.", {"Correction: publish Blue.", [{:approve, "publish"}, :resume]}],
    max_turns: 2,
    reviewer: reviewer
  )

entry =
  Eval.Case.new("correct and publish", scenario,
    expected: "Published Blue",
    run_opts: [continuation: config]
  )

once =
  Eval.evaluator("published once", fn %{trajectory: [draft, corrected]} ->
    {:ok, record} = Continuation.get(store, corrected.continuation_id)

    record.status == :completed and :ets.lookup(effects, draft.run_id) == [] and
      :ets.lookup(effects, corrected.run_id) == [{corrected.run_id, "Blue"}]
  end)

report =
  Eval.run(ExAgent.new(model: model, tools: [publish]), [entry],
    repeat: 2,
    evaluators: [Eval.equals(), Eval.tool_called("publish", times: 1, status: :succeeded), once]
  )

IO.puts(Eval.Report.format(report))
true = report.summary.reliability[2].pass_hat_k == 1.0
