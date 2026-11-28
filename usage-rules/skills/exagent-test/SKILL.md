---
name: exagent-test
description: >
  Use this skill to test an ExAgent 3.0 integration offline with
  ExAgent.Models.Test, assert tool calls or stream terminals in ExUnit, or
  build a deterministic regression case with ExAgent.Eval and mix exagent.eval.
---

# Test an ExAgent integration

From the ExAgent dependency root, read `docs/guides/testing.md`. Use
`%ExAgent.Models.Test{script: [...]}` to exercise the public loop without
provider credentials. The shorthand `"test"` produces a fixed response.

- Script one item per model request, including the next turn after a tool
  and each expected correction. String items produce text. Use
  `{:tool_calls, [%ExAgent.Message.Part.ToolCall{tool_name: name,
  tool_call_id: id, args: args}]}` for a call. A two-argument script function
  can inspect the messages and request parameters before returning an item.
  An exhausted script fails the next request.
- Assert the `:succeeded` terminal and expected output. Verify the matching
  `ExAgent.Message.Part.ToolReturn` in `result.new_messages` by its name,
  call ID and status. Check business effects in the host's test store.
- When testing streaming, enumerate once and check the final result as well
  as the deltas. Scripted usage can be set explicitly where the test needs a
  usage number.
- Set `config :req_llm, load_dotenv: false` before app startup in test.
  Keep provider tests explicitly opt-in in ExUnit.

## Score a regression case offline

```elixir
defmodule Example.OrderEval do
  alias ExAgent.Eval

  def evaluate(model) do
    agent = ExAgent.new(model: model)

    cases = [
      Eval.Case.new("pending-order", "What is the status of order 9?", expected: "pending")
    ]

    Eval.run(agent, cases, evaluators: [Eval.equals()])
  end
end
```

Run the case with `%ExAgent.Models.Test{script: ["pending"]}` and again
with `["shipped"]`. Assert that one passes and one fails with a grade.
Check `report.summary.errors`, `grading_error_runs` and grading coverage
before using the pass rate as a gate. Use
`Eval.tool_called(name, status: :succeeded, args: predicate)` when a
specific invocation must complete.

For `mix exagent.eval` in CI, follow **Replay an evaluation suite in CI** in
the guide. Use explicit replay and keep its case and cassette paired. For a
confirmed, authorized C7 root turn, see **Capture a persisted turn for CI**
for redaction and `mix exagent.eval.capture` (candidate).
