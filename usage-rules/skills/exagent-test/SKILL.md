---
name: exagent-test
description: >
  Use this skill when testing an ExAgent 3.0 app offline with scripted model
  turns, stream terminals or tool receipts, or replaying a deterministic
  Eval regression case in ExUnit or CI. Includes 3.1 candidate verdict,
  tool sequence, budget and request-prefix checks.
---

# Test an ExAgent integration

## When to use

| Need | Entry |
|---|---|
| Exercise a model/tool loop offline | `%ExAgent.Models.Test{script: [...]}` |
| Control stream chunks, usage and terminal | `ExAgent.Models.Test.stream/2` |
| Score a portable regression case | `Eval.Case.new/3` and `Eval.run/3` |
| Replay deterministic provider fixtures | `ExAgent.Fixture` and `mix exagent.eval` |
| Detect changes in repeated requests | `ExAgent.Case.assert_stable_prefix/3` (candidate) |

## Exact APIs

- Script items are text, `{:tool_calls, [%ExAgent.Message.Part.ToolCall{}]}`,
  a `Message.Response`, a stream fixture, or a two-argument function of
  messages and parameters that returns an item.
- `ExAgent.Models.Test.stream(events, terminal)` ends with
  `{:finish, response}` or `{:error, %ExAgent.RequestError{}}`.
  Supply a successful finish of `:stop` or `:tool_calls`.
- `Eval.run(target, cases, evaluators: evaluators)` returns an
  `%ExAgent.Eval.Report{}`. Target is an agent or a two-argument function.
  `Eval.equals/0` grades expected output. `Eval.tool_called/2` can check
  `status: :succeeded` and `args: predicate`.
- `Eval.output_checks/1` (candidate) scores passed verdicts over selected
  names. Absent selected names count as unpassed and appear in the reason
  unless you set `require_present: false`. `Eval.tool_sequence/2` (candidate)
  reads chronological function calls from an agent run or scenario and
  excludes output tool submissions and retries. It supports `:exact`,
  `:in_order` subsequences and `:any_order` with equal frequencies.
  `Eval.budget/1` (candidate) checks exact request/tool counts and fails a
  cost limit when the full cost is unknown.
- `ExAgent.Case.assert_stable_prefix/3` (candidate) accepts a Test agent or
  a zero-argument factory, with `runs: 2` and `run_opts: []` by default.
  It compares the first projection across runs and checks for stable system,
  tools, output and an unchanged history prefix from one request to the next.
  Supply offline application tools and hooks.
- Capture an authorized persisted turn with `mix exagent.eval.capture`
  (candidate) after enabling and reviewing redacted retained evidence.

## Canonical complete snippet

```elixir
alias ExAgent.{Eval, Models.Test}

cases = [
  Eval.Case.new("pending-order", "What is the status of order 9?", expected: "pending")
]

evaluate = fn answer ->
  target = ExAgent.new(model: %Test{script: [answer]})
  Eval.run(target, cases, evaluators: [Eval.equals()])
end

%{passed: 1, errors: 0, grading_error_runs: 0, grading_coverage: %{scored: 1}} =
  evaluate.("pending").summary

%{passed: 0, errors: 0, grading_error_runs: 0, grading_coverage: %{scored: 1}} =
  evaluate.("shipped").summary
```

## Hard invariants & pitfalls

- A nonempty script needs one item per model request, including the follow-up
  after a tool, any correction and the `final_result` call in `:tool` mode.
  Exhaustion fails. Use `"test"` for a fixed generic response.
- Assert terminal status and the matching `Message.Part.ToolReturn` call ID
  and status in `result.new_messages`. Assert business effects in the host.
  Consume streams once and check both drafts and the final terminal.
- Disable ReqLLM dotenv loading before app startup with
  `config :req_llm, load_dotenv: false` in test. Keep live-provider cases opt-in.
- Check target errors, grading errors and scored coverage before gating on
  pass rate. Replay a versioned case with its matching cassette. Stub the
  tool effects explicitly.

## Verify

Run the app's ExUnit suite with offline fixtures. Force an incorrect answer
and assert a scored failure. For cassette replay and redacted capture, read
`docs/guides/testing.md` from the dependency root.
