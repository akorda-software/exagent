---
name: exagent-run-agent
description: >
  Use this skill when building or debugging an ExAgent one-shot agent,
  validating the result or consuming a lazy stream in an Elixir application.
  Covers model state, prompt admission, per-run output overrides, child runs,
  pauses and operational errors.
---

# Run an ExAgent agent

## When to use

| Need | Entry |
|---|---|
| One request lifecycle | `ExAgent.run/3` |
| Inspect the first model request before dispatch | `ExAgent.preview_request/3` (candidate) |
| Progressive response or cancellation on disconnect | `ExAgent.run_stream/3` |
| Restore an approved revision | `ExAgent.resume/3` or `ExAgent.resume_stream/3` |
| Authoritative conversation owner | Load `exagent-server` |
| Provider or credential selection | Load `exagent-models` |

## Exact APIs

- `ExAgent.new/1` takes keyword options. Set `model:` and optionally
  `instructions:`, `tools:`, `output:` or `model_settings:`. Invalid configuration
  raises `ArgumentError` before IO. Merge overlays with `Keyword.merge/2`.
- `ExAgent.run(agent, prompt, opts)` accepts text or a supported list of user
  parts. It returns `{:ok, %ExAgent.Result{}}` or `{:error, %ExAgent.RunError{}}`.
- `ExAgent.run!/3` returns the accepted output or raises `ExAgent.RunError` or
  `ExAgent.RunPaused`.
- `ExAgent.resume(agent_or_catalog, ref, continuation: config)` accepts the
  exact authorized reference from the decision, supply or recovery reply.
- For a one-shot follow-up, thread `%{agent | model: result.model}` and pass
  `message_history: result.messages` after a successful turn.
- `ExAgent.preview_request/3` (candidate) runs instruction callbacks with
  `:deps` and projects optional `:message_history`. Check `skipped_hooks` for
  memory preloads and before-request hooks. For a `:prompted` union, inspect
  `preview.output.rendered_schema` for the named wrapper.
  For `output_strict: true` (candidate), inspect `preview.output.wire_schema`.
  With agent-level `strict_tools: true`, the preview also reports `strict_tools`.
- The candidate per-run options are `:output`, `:output_mode`, `:output_repair`,
  `:output_schema_format`, `:output_strict`, `:output_stream` and `:output_checks`.
  Pass them to `run/3`, `run!/3`, `run_stream/3` or `preview_request/3`. A new
  `output:` resets the other six policies to their defaults before applying
  explicit options. Omitting it inherits absent policies from the agent.
  Use these overrides for volatile runs and preview. For a volatile Server
  turn, `chat/3` and `send_message/3` take the same keys and `regenerate/2`
  takes them via `run_options:`. A queued turn is checked again at dispatch.
- Use `ExAgent.run_child/4` with a trusted parent context for a scoped child.
  `max_depth: 1` (candidate) allows the immediate child and rejects further
  delegation. Ancestor limits still apply. Use this option in volatile runs.
- Set `output_stream: [stream_text_fields: [:summary], not_null: [:vendor]]`
  (candidate) on the agent to let `:output_partial` include open UTF-8 text
  once `vendor` is complete and non-null. Offer these fields at the top level.
  Text prefixes preserve complete JSON escapes. Each branch applies its own
  configured fields. Prompted `:lenient` previews wait for the first closing
  tag of a leading `<think>` block.
- Read `result.output_checks` (candidate) on accepted live runs with named
  checks. `:failed` and `:error` verdicts are advisory. After a durable
  terminal is restored, this field is `nil`.

## Canonical complete snippet

```elixir
alias ExAgent.{Models.Test, Result, RunError}

agent =
  ExAgent.new(
    model: %Test{script: ["Order 94 is packed.", "It ships today."]},
    instructions: "Give the verified order status in one sentence.",
    model_settings: [max_tokens: 128, temperature: 0.0]
  )

{:ok, %Result{status: :succeeded, output: "Order 94 is packed."} = first} =
  ExAgent.run(agent, "What is the status of order 94?", [])

next =
  ExAgent.run_stream(%{agent | model: first.model}, "When will it ship?",
    message_history: first.messages
  )

Enum.reduce(next, nil, fn
  {:result, %Result{status: :succeeded, output: output}}, _ -> {:answer, output}
  {:result, %Result{status: :paused, continuation: ref}}, _ -> {:pending, ref}
  {:error, %RunError{reason: reason, partial: partial}}, _ -> {:failed, reason, partial}
  _event, outcome -> outcome
end)
```

Expected terminal is `{:answer, "It ships today."}`. The error branch is an
in-process value. Project it before external logging or delivery.

**Candidate API.** Inspect the first request using the agent above.

```elixir
{:ok, preview} = ExAgent.preview_request(agent, "What is the status of order 94?")
["Give the verified order status in one sentence."] = preview.instructions
```

## Hard invariants & pitfalls

- Deliver only `:succeeded` output. Preserve `:paused` as work awaiting host
  action. Reconcile unknown effects before submitting a new write.
- Constructing a stream is lazy. Enumerate once. Deltas and `:output_partial`
  are provisional. Cancel or close suspended enumeration on disconnect.
- A fully consumed stream produces one `{:result, result}` or `{:error, error}`.
  Allow a catch-all for progress and new types. Keep incomplete provider
  diagnostics out of future history.
- Carry TestModel state between turns when using a script. Include every
  expected request and preserve verified history only.
- Treat live result/model and errors as potentially sensitive. Use the
  message and event projections when exporting data.

## Verify

Run the snippet in the app's test environment. Assert both accepted outputs and
an error or pause branch. Read `docs/guides/getting-started.md` and
`docs/guides/runtime-and-events.md` from the dependency root.
