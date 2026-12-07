---
name: exagent-coordination
description: >
  Use this skill when an ExAgent 3 agent calls a specialist, runs a scoped
  child from a tool, exposes a subagent catalog or a model-free tool step,
  transfers the answer, or orchestrates durable serial, routed, parallel or
  manifest-based work. For keyed actors or signal routing load exagent-actors.
---

# Coordinate agent executions

## When to use

| Need | Entry |
|---|---|
| Parent tool call gets a specialist's output and continues | `Coordination.delegation_tool/2` |
| Host-written callable needs a scoped sub-run | `ExAgent.run_child/4` with the live parent context |
| Model selects who answers the current turn | `Handoff.new/1` (candidate) and agent `:handoffs` (candidate) |
| Bundle 1–32 specialists behind one closed tool | `Coordination.subagent_tool/2` (candidate) |
| Host-owned versioned fail-fast sequence | `Coordination.Composition` (candidate) |
| Host selector, bounded parallelism, or repeated template | `Coordination.Flow` (candidate) |
| Local function tool as a durable Composition/Flow leaf | `Coordination.ToolStep` (candidate) |
| Keyed actors, Topology, Signal, Router, Bus, Journal, Webhook | Load `exagent-actors` |
| Shared participant state or detached work | Load `exagent-session` or `exagent-jobs` |

## Exact APIs

- `Coordination.delegation_tool(delegate, opts)` returns a tool. The delegate
  is an agent or a two-argument builder `fn ctx, args -> agent end`.
  Set `name:` and optionally `prompt_arg:` (default `"prompt"`). Volatile
  `history: :transcript` (candidate) and `max_depth:` (candidate) are also
  accepted on volatile runs and rejected on durable continuations.
- `Coordination.subagent_tool(specialists, opts)` (candidate) exposes 1–32
  named specialists under one closed `{"agent": enum, "prompt": string}` tool
  compatible with `strict_tools: true`. Volatile only.
- `ExAgent.run_child(ctx, child, prompt, opts)` returns the standard run
  result or error with the parent's live execution scope (volatile `max_depth:`
  (candidate) bounds recursive nesting).
- `Handoff.new(id: "claims", description: description, agent: specialist)`
  (candidate) generates `transfer_to_claims` via `:handoffs` (candidate).
  Its optional `note` is model data. The last target is `result.handoff_target`.
- `Coordination.Composition.new(id: id, version: version, steps: steps)`
  (candidate) declares a sequence. Each step needs `:id`, `:agent`,
  `:definition`, `:policy`, `:model_ref`, `:output_ref` and `:model_codec`.
- `Coordination.ToolStep.new(id, tool, refs, opts)` (candidate) wraps a local
  function tool as a durable Composition or Flow leaf without Oban; pass
  versioned `:definition` and `:policy` refs (optional `:output_ref`, `:input`,
  `:input_version`) and a JSON object encoded as text. Output is the JSON text
  of successful tool content; any non-success fails the leaf.
- `Coordination.Flow.new/1` (candidate) accepts `kind: :router`,
  `:parallel` or `:map`. Router takes `select:`/`select_version:` and `steps:`.
  Parallel takes `steps:`. Map takes `template:` and a manifest of unique
  string IDs with JSON inputs. Version a custom `merge:` with `merge_version:`.
- `Coordination.Composition.run/3` (candidate) and `Coordination.Flow.run/3`
  (candidate) take the definition, input and `continuation: config`.
  Their `Coordination.Composition.resume/3` (candidate) and
  `Coordination.Flow.resume/3` (candidate) take the same definition,
  the exact reference and opts with the continuation configuration. Handle
  `{:ok, result}` with `Coordination.Result` (candidate) or `{:error, %ExAgent.RunError{}}`.

## Canonical complete snippet

```elixir
alias ExAgent.{Coordination, Message, Models.Test, Result}
alias ExAgent.Message.Part.{ToolCall, ToolReturn}

specialist = ExAgent.new(model: %Test{script: ["Send the replacement to the original address."]})
consult = Coordination.delegation_tool(specialist, name: "resolve_delivery")

call = %ToolCall{
  tool_name: "resolve_delivery",
  tool_call_id: "delivery-1",
  args: %{"prompt" => "Which address should receive the replacement?"}
}

controller = ExAgent.new(
  model: %Test{script: [{:tool_calls, [call]}, "Use the original address."]},
  tools: [consult]
)

{:ok, %Result{status: :succeeded, output: "Use the original address.", request_count: 3} = result} =
  ExAgent.run(controller, "Resolve the delivery issue.", [])

true = Enum.any?(Message.parts(result.new_messages), fn
  %ToolReturn{tool_call_id: "delivery-1", status: :succeeded} -> true
  _ -> false
end)
```

## Hard invariants & pitfalls

- Use the live context for child work. Every ancestor constrains authority,
  limits and deadlines. Parent usage includes child usage once.
- Transfer preserves root IDs and the remaining limits, and the chosen
  specialist supplies the answer. Competing transfers fail before batch IO
  with `:multiple_handoffs`. The transfer view is bounded and drops opaque
  reasoning by default. Attachment sharing requires explicit grants and a
  capable destination.
- Durable workflows store a portable binding and confirmed steps. Rebuild
  the same trusted versioned code, codec, policies and mappings. Resume a
  matching ready revision; reconcile unknown effects before dispatch.
- Flow `:collect` keeps confirmed failed branches in ordered outcomes.
  `:fail_fast` stops new admissions. Inspect `error_phase`/`error_step_id` on
  workflow failure. Reported checkpoint failure can retain a save-only token.

## Verify

Test parent and child call counts, denied authority, and the confirmed tool
receipt offline. For handoff and workflow fixtures, use
`docs/guides/coordination.md` and `examples/coordination_workflows.exs`.
